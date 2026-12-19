#include "usb_bridge.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOMessage.h>
#include <IOKit/usb/IOUSBLib.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MLT_MAX_INTERFACES 32
#define MLT_MAX_ENDPOINTS  16

typedef struct {
    IOUSBInterfaceInterface190 **intf;
    uint8_t interface_number;
    uint8_t alt_setting;
} mlt_usb_intf_t;

typedef struct {
    int valid;
    int intf_index;
    uint8_t pipe_ref;
    uint8_t transfer_type; // kUSBBulk, kUSBInterrupt, kUSBIsoc
    uint16_t max_packet_size;
} mlt_usb_pipe_t;

struct mlt_usb_device {
    IOUSBDeviceInterface182 **dev;
    uint32_t location_id;
    pthread_mutex_t lock;

    int intf_count;
    mlt_usb_intf_t intfs[MLT_MAX_INTERFACES];

    // Indexed by [ep_num (0..15)][is_in (0=OUT, 1=IN)]
    mlt_usb_pipe_t pipes[MLT_MAX_ENDPOINTS][2];
};

static int map_ioreturn_to_linux_errno(IOReturn kr) {
    switch (kr) {
        case kIOReturnSuccess:          return 0;
        case kIOUSBPipeStalled:         return -32;  // -EPIPE
        case kIOUSBTransactionTimeout:  return -110; // -ETIMEDOUT
        case kIOReturnAborted:          return -104; // -ECONNRESET
        case kIOReturnNoDevice:
        case kIOReturnNotResponding:    return -19;  // -ENODEV
        case kIOReturnOverrun:          return -75;  // -EOVERFLOW
        case kIOReturnUnderrun:         return -121; // -EREMOTEIO
        case kIOReturnBadArgument:      return -22;  // -EINVAL
        case kIOReturnExclusiveAccess:  return -16;  // -EBUSY
        default:                        return -71;  // -EPROTO
    }
}

static void close_all_interfaces_locked(mlt_usb_device_t *d) {
    memset(d->pipes, 0, sizeof(d->pipes));
    for (int i = 0; i < d->intf_count; i++) {
        if (d->intfs[i].intf) {
            (*d->intfs[i].intf)->USBInterfaceClose(d->intfs[i].intf);
            (*d->intfs[i].intf)->Release(d->intfs[i].intf);
            d->intfs[i].intf = NULL;
        }
    }
    d->intf_count = 0;
}

static void scan_interface_pipes_locked(mlt_usb_device_t *d, int idx) {
    IOUSBInterfaceInterface190 **intf = d->intfs[idx].intf;
    if (!intf) return;

    // Clear existing pipes belonging to this interface index
    for (int ep = 0; ep < MLT_MAX_ENDPOINTS; ep++) {
        for (int dir = 0; dir < 2; dir++) {
            if (d->pipes[ep][dir].valid && d->pipes[ep][dir].intf_index == idx) {
                d->pipes[ep][dir].valid = 0;
            }
        }
    }

    UInt8 num_eps = 0;
    if ((*intf)->GetNumEndpoints(intf, &num_eps) != kIOReturnSuccess) return;

    for (UInt8 pipe_ref = 1; pipe_ref <= num_eps; pipe_ref++) {
        UInt8 direction = 0, number = 0, transfer_type = 0, interval = 0;
        UInt16 max_pkt = 0;
        if ((*intf)->GetPipeProperties(intf, pipe_ref, &direction, &number, &transfer_type, &max_pkt, &interval) == kIOReturnSuccess) {
            if (number < MLT_MAX_ENDPOINTS) {
                int is_in = (direction == kUSBIn) ? 1 : 0;
                d->pipes[number][is_in].valid = 1;
                d->pipes[number][is_in].intf_index = idx;
                d->pipes[number][is_in].pipe_ref = pipe_ref;
                d->pipes[number][is_in].transfer_type = transfer_type;
                d->pipes[number][is_in].max_packet_size = max_pkt;
            }
        }
    }
}

static void open_all_interfaces_locked(mlt_usb_device_t *d) {
    close_all_interfaces_locked(d);
    if (!d->dev) return;

    IOUSBFindInterfaceRequest req;
    req.bInterfaceClass = kIOUSBFindInterfaceDontCare;
    req.bInterfaceSubClass = kIOUSBFindInterfaceDontCare;
    req.bInterfaceProtocol = kIOUSBFindInterfaceDontCare;
    req.bAlternateSetting = kIOUSBFindInterfaceDontCare;

    io_iterator_t iter = 0;
    if ((*d->dev)->CreateInterfaceIterator(d->dev, &req, &iter) != kIOReturnSuccess) {
        return;
    }

    io_service_t usb_intf = 0;
    while ((usb_intf = IOIteratorNext(iter)) != 0) {
        if (d->intf_count >= MLT_MAX_INTERFACES) {
            IOObjectRelease(usb_intf);
            break;
        }
        IOCFPlugInInterface **plug = NULL;
        SInt32 score = 0;
        IOReturn kr = IOCreatePlugInInterfaceForService(
            usb_intf,
            kIOUSBInterfaceUserClientTypeID,
            kIOCFPlugInInterfaceID,
            &plug,
            &score
        );
        IOObjectRelease(usb_intf);
        if (kr != kIOReturnSuccess || !plug) continue;

        IOUSBInterfaceInterface190 **intf = NULL;
        HRESULT hr = (*plug)->QueryInterface(
            plug,
            CFUUIDGetUUIDBytes(kIOUSBInterfaceInterfaceID190),
            (LPVOID *)&intf
        );
        (*plug)->Release(plug);
        if (hr != S_OK || !intf) continue;

        kr = (*intf)->USBInterfaceOpenSeize(intf);
        if (kr != kIOReturnSuccess) {
            kr = (*intf)->USBInterfaceOpen(intf);
        }
        if (kr != kIOReturnSuccess) {
            (*intf)->Release(intf);
            continue;
        }

        UInt8 intf_num = 0, alt_setting = 0;
        (*intf)->GetInterfaceNumber(intf, &intf_num);
        (*intf)->GetAlternateSetting(intf, &alt_setting);

        int idx = d->intf_count++;
        d->intfs[idx].intf = intf;
        d->intfs[idx].interface_number = intf_num;
        d->intfs[idx].alt_setting = alt_setting;
        scan_interface_pipes_locked(d, idx);
    }
    IOObjectRelease(iter);
}

int mlt_usb_open(uint32_t location_id, mlt_usb_device_t **out_dev, char *err_buf, size_t err_len) {
    if (!out_dev) return -1;
    *out_dev = NULL;

    CFMutableDictionaryRef match = IOServiceMatching("IOUSBHostDevice");
    if (!match) {
        match = IOServiceMatching(kIOUSBDeviceClassName);
    }
    if (!match) {
        if (err_buf && err_len > 0) snprintf(err_buf, err_len, "Failed to create IOKit USB matching dictionary");
        return -1;
    }

    io_iterator_t iter = 0;
    kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter);
    if (kr != KERN_SUCCESS) {
        if (err_buf && err_len > 0) snprintf(err_buf, err_len, "IOServiceGetMatchingServices failed (0x%x)", kr);
        return kr;
    }

    io_service_t found = 0;
    io_service_t svc = 0;
    while ((svc = IOIteratorNext(iter)) != 0) {
        CFTypeRef prop = IORegistryEntryCreateCFProperty(svc, CFSTR("locationID"), kCFAllocatorDefault, 0);
        if (prop) {
            uint32_t loc = 0;
            if (CFGetTypeID(prop) == CFNumberGetTypeID()) {
                CFNumberGetValue((CFNumberRef)prop, kCFNumberSInt32Type, &loc);
            }
            CFRelease(prop);
            if (loc == location_id) {
                found = svc;
                break;
            }
        }
        IOObjectRelease(svc);
    }
    IOObjectRelease(iter);

    if (!found) {
        if (err_buf && err_len > 0) snprintf(err_buf, err_len, "USB device (location 0x%08x) not found — it may have been unplugged", location_id);
        return kIOReturnNoDevice;
    }

    IOCFPlugInInterface **plug = NULL;
    SInt32 score = 0;
    kr = IOCreatePlugInInterfaceForService(
        found,
        kIOUSBDeviceUserClientTypeID,
        kIOCFPlugInInterfaceID,
        &plug,
        &score
    );
    IOObjectRelease(found);
    if (kr != kIOReturnSuccess || !plug) {
        if (err_buf && err_len > 0) snprintf(err_buf, err_len, "Cannot create USB plugin interface (0x%x)", kr);
        return kr ? kr : -1;
    }

    IOUSBDeviceInterface182 **dev = NULL;
    HRESULT hr = (*plug)->QueryInterface(
        plug,
        CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID182),
        (LPVOID *)&dev
    );
    (*plug)->Release(plug);
    if (hr != S_OK || !dev) {
        if (err_buf && err_len > 0) snprintf(err_buf, err_len, "QueryInterface(IOUSBDeviceInterface182) failed");
        return -1;
    }

    kr = (*dev)->USBDeviceOpenSeize(dev);
    if (kr != kIOReturnSuccess) {
        kr = (*dev)->USBDeviceOpen(dev);
    }
    if (kr != kIOReturnSuccess) {
        (*dev)->Release(dev);
        if (err_buf && err_len > 0) {
            if (kr == kIOReturnExclusiveAccess) {
                snprintf(err_buf, err_len, "Device is exclusively held by macOS (if it is a USB drive, eject/unmount it in Finder first; system keyboards/HID/Ethernet drivers may also block capture)");
            } else {
                snprintf(err_buf, err_len, "Failed to open USB device (IOKit error 0x%x)", kr);
            }
        }
        return kr;
    }

    mlt_usb_device_t *handle = (mlt_usb_device_t *)calloc(1, sizeof(mlt_usb_device_t));
    if (!handle) {
        (*dev)->USBDeviceClose(dev);
        (*dev)->Release(dev);
        return -1;
    }
    handle->dev = dev;
    handle->location_id = location_id;
    pthread_mutex_init(&handle->lock, NULL);

    pthread_mutex_lock(&handle->lock);
    open_all_interfaces_locked(handle);
    pthread_mutex_unlock(&handle->lock);

    *out_dev = handle;
    return 0;
}

void mlt_usb_close(mlt_usb_device_t *d) {
    if (!d) return;
    pthread_mutex_lock(&d->lock);
    close_all_interfaces_locked(d);
    if (d->dev) {
        (*d->dev)->USBDeviceClose(d->dev);
        (*d->dev)->Release(d->dev);
        d->dev = NULL;
    }
    pthread_mutex_unlock(&d->lock);
    pthread_mutex_destroy(&d->lock);
    free(d);
}

int mlt_usb_control(
    mlt_usb_device_t *d,
    const uint8_t setup[8],
    uint8_t *buf,
    uint32_t len,
    uint32_t *actual_len,
    int *linux_errno
) {
    if (actual_len) *actual_len = 0;
    if (linux_errno) *linux_errno = 0;
    if (!d || !d->dev) {
        if (linux_errno) *linux_errno = -19;
        return -1;
    }

    uint8_t bmRequestType = setup[0];
    uint8_t bRequest      = setup[1];
    uint16_t wValue       = (uint16_t)setup[2] | ((uint16_t)setup[3] << 8);
    uint16_t wIndex       = (uint16_t)setup[4] | ((uint16_t)setup[5] << 8);
    uint16_t wLength      = (uint16_t)setup[6] | ((uint16_t)setup[7] << 8);

    // Handle SET_CONFIGURATION via IOKit SetConfiguration so macOS updates pipes & interfaces!
    if (bmRequestType == 0x00 && bRequest == 0x09) {
        pthread_mutex_lock(&d->lock);
        close_all_interfaces_locked(d);
        IOReturn kr = (*d->dev)->SetConfiguration(d->dev, (UInt8)(wValue & 0xFF));
        if (kr == kIOReturnSuccess) {
            open_all_interfaces_locked(d);
        }
        pthread_mutex_unlock(&d->lock);
        if (kr != kIOReturnSuccess) {
            if (linux_errno) *linux_errno = map_ioreturn_to_linux_errno(kr);
            return -1;
        }
        return 0;
    }

    // Handle SET_INTERFACE via IOKit SetAlternateInterface
    if (bmRequestType == 0x01 && bRequest == 0x0B) {
        uint8_t intf_num = (uint8_t)(wIndex & 0xFF);
        uint8_t alt_val  = (uint8_t)(wValue & 0xFF);
        pthread_mutex_lock(&d->lock);
        IOReturn kr = kIOReturnNotFound;
        for (int i = 0; i < d->intf_count; i++) {
            if (d->intfs[i].interface_number == intf_num && d->intfs[i].intf) {
                kr = (*d->intfs[i].intf)->SetAlternateInterface(d->intfs[i].intf, alt_val);
                if (kr == kIOReturnSuccess) {
                    d->intfs[i].alt_setting = alt_val;
                    scan_interface_pipes_locked(d, i);
                }
                break;
            }
        }
        pthread_mutex_unlock(&d->lock);
        if (kr != kIOReturnSuccess) {
            if (linux_errno) *linux_errno = map_ioreturn_to_linux_errno(kr);
            return -1;
        }
        return 0;
    }

    // Handle CLEAR_FEATURE(ENDPOINT_HALT) via ClearPipeStallBothEnds
    if (bmRequestType == 0x02 && bRequest == 0x01 && wValue == 0x0000) {
        uint8_t ep_addr = (uint8_t)(wIndex & 0xFF);
        uint8_t ep_num  = ep_addr & 0x0F;
        int is_in       = (ep_addr & 0x80) ? 1 : 0;
        pthread_mutex_lock(&d->lock);
        if (ep_num < MLT_MAX_ENDPOINTS && d->pipes[ep_num][is_in].valid) {
            int idx = d->pipes[ep_num][is_in].intf_index;
            uint8_t pipe_ref = d->pipes[ep_num][is_in].pipe_ref;
            if (idx >= 0 && idx < d->intf_count && d->intfs[idx].intf) {
                (*d->intfs[idx].intf)->ClearPipeStallBothEnds(d->intfs[idx].intf, pipe_ref);
            }
        }
        pthread_mutex_unlock(&d->lock);
        return 0;
    }

    // Ignore SET_ADDRESS (macOS host controller already assigned the real bus address)
    if (bmRequestType == 0x00 && bRequest == 0x05) {
        return 0;
    }

    IOUSBDevRequestTO req;
    memset(&req, 0, sizeof(req));
    req.bmRequestType = bmRequestType;
    req.bRequest = bRequest;
    req.wValue = wValue;
    req.wIndex = wIndex;
    req.wLength = (wLength <= len) ? wLength : (uint16_t)len;
    req.pData = (req.wLength > 0) ? buf : NULL;
    req.noDataTimeout = 5000;
    req.completionTimeout = 5000;

    IOReturn kr = (*d->dev)->DeviceRequestTO(d->dev, &req);
    if (kr != kIOReturnSuccess) {
        // Short control IN read (kIOReturnUnderrun) with >0 bytes is valid in USB!
        if (kr == kIOReturnUnderrun && (bmRequestType & 0x80) != 0) {
            if (actual_len) *actual_len = req.wLenDone;
            return 0;
        }
        if (linux_errno) *linux_errno = map_ioreturn_to_linux_errno(kr);
        return -1;
    }
    if (actual_len) *actual_len = req.wLenDone;
    return 0;
}

int mlt_usb_transfer(
    mlt_usb_device_t *d,
    uint8_t ep_num,
    int is_in,
    uint8_t *buf,
    uint32_t len,
    uint32_t *actual_len,
    int *linux_errno
) {
    if (actual_len) *actual_len = 0;
    if (linux_errno) *linux_errno = 0;
    if (!d || !d->dev || ep_num >= MLT_MAX_ENDPOINTS) {
        if (linux_errno) *linux_errno = -22;
        return -1;
    }

    int dir = is_in ? 1 : 0;
    pthread_mutex_lock(&d->lock);
    if (!d->pipes[ep_num][dir].valid) {
        // Attempt lazy interface rescan once if pipes weren't discovered yet
        open_all_interfaces_locked(d);
    }
    if (!d->pipes[ep_num][dir].valid) {
        pthread_mutex_unlock(&d->lock);
        if (linux_errno) *linux_errno = -2; // -ENOENT
        return -1;
    }
    int idx = d->pipes[ep_num][dir].intf_index;
    uint8_t pipe_ref = d->pipes[ep_num][dir].pipe_ref;
    uint8_t xfer_type = d->pipes[ep_num][dir].transfer_type;
    IOUSBInterfaceInterface190 **intf = d->intfs[idx].intf;
    if (intf) {
        (*intf)->AddRef(intf);
    }
    pthread_mutex_unlock(&d->lock);

    if (!intf) {
        if (linux_errno) *linux_errno = -19;
        return -1;
    }

    IOReturn kr = kIOReturnUnsupported;
    UInt32 size = (UInt32)len;

    if (xfer_type == kUSBBulk) {
        if (is_in) {
            kr = (*intf)->ReadPipeTO(intf, pipe_ref, buf, &size, 5000, 10000);
        } else {
            kr = (*intf)->WritePipeTO(intf, pipe_ref, buf, size, 5000, 10000);
        }
    } else if (xfer_type == kUSBInterrupt) {
        if (is_in) {
            kr = (*intf)->ReadPipe(intf, pipe_ref, buf, &size);
        } else {
            kr = (*intf)->WritePipe(intf, pipe_ref, buf, size);
        }
    } else {
        (*intf)->Release(intf);
        if (linux_errno) *linux_errno = -38; // -ENOSYS (Isochronous not bridged)
        return -1;
    }

    (*intf)->Release(intf);

    if (kr != kIOReturnSuccess) {
        if (kr == kIOReturnUnderrun && is_in) {
            if (actual_len) *actual_len = size;
            return 0;
        }
        if (linux_errno) *linux_errno = map_ioreturn_to_linux_errno(kr);
        return -1;
    }
    if (actual_len) *actual_len = size;
    return 0;
}

void mlt_usb_abort_endpoint(mlt_usb_device_t *d, uint8_t ep_num, int is_in) {
    if (!d || ep_num >= MLT_MAX_ENDPOINTS) return;
    int dir = is_in ? 1 : 0;
    pthread_mutex_lock(&d->lock);
    if (d->pipes[ep_num][dir].valid) {
        int idx = d->pipes[ep_num][dir].intf_index;
        uint8_t pipe_ref = d->pipes[ep_num][dir].pipe_ref;
        if (idx >= 0 && idx < d->intf_count && d->intfs[idx].intf) {
            (*d->intfs[idx].intf)->AbortPipe(d->intfs[idx].intf, pipe_ref);
        }
    }
    pthread_mutex_unlock(&d->lock);
}
