#ifndef MLT_USB_BRIDGE_H
#define MLT_USB_BRIDGE_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct mlt_usb_device mlt_usb_device_t;

/// Opens a macOS USB device exclusively by its IORegistry `locationID` for USB/IP forwarding.
/// Returns 0 on success, or non-zero IOReturn on error (with human-readable reason in err_buf).
int mlt_usb_open(uint32_t location_id, mlt_usb_device_t **out_dev, char *err_buf, size_t err_len);

/// Releases all opened interfaces and closes the macOS USB device so macOS reclaims it.
void mlt_usb_close(mlt_usb_device_t *dev);

/// Executes a USB control transfer (EP 0) using raw 8-byte setup packet.
/// Handles SET_CONFIGURATION, SET_INTERFACE, and CLEAR_FEATURE(ENDPOINT_HALT) via IOKit calls.
/// Returns 0 on success (with *actual_len set), or -1 on error (with negative Linux errno in *linux_errno).
int mlt_usb_control(
    mlt_usb_device_t *dev,
    const uint8_t setup[8],
    uint8_t *buf,
    uint32_t len,
    uint32_t *actual_len,
    int *linux_errno
);

/// Executes a Bulk or Interrupt transfer on endpoint `ep_num` (1..15) with `is_in` (1=IN, 0=OUT).
/// Returns 0 on success (with *actual_len set), or -1 on error (with negative Linux errno in *linux_errno).
int mlt_usb_transfer(
    mlt_usb_device_t *dev,
    uint8_t ep_num,
    int is_in,
    uint8_t *buf,
    uint32_t len,
    uint32_t *actual_len,
    int *linux_errno
);

/// Aborts pending transfers on a specific endpoint (used for USBIP_CMD_UNLINK).
void mlt_usb_abort_endpoint(mlt_usb_device_t *dev, uint8_t ep_num, int is_in);

#ifdef __cplusplus
}
#endif

#endif
