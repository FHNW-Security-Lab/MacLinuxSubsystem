import Foundation
import Carbon
import AppKit
import MLTShared

/// Dynamically synthesizes an XKB keymap directly from the active macOS keyboard layout
/// (e.g. `AltGr WEur v1.6` where Option/Alt+a -> ä, Option+o -> ö, Option+u -> ü, Option+s -> ß, Option+e -> €)
/// using Carbon `UCKeyTranslate`, with a clean built-in `de-us` fallback!
public enum XKBKeymapGenerator {
    public struct KeyMapping {
        public let macVK: UInt16
        public let evdev: UInt32      // Linux input-event-codes.h KEY_*
        public let xkbName: String    // XKB symbolic key name (e.g. "AC01")
    }

    // Complete ANSI/ISO macOS virtual keycode -> Linux evdev + XKB key name table
    public static let printableMappings: [KeyMapping] = [
        // Number row
        KeyMapping(macVK: 0x32, evdev: 41, xkbName: "TLDE"),
        KeyMapping(macVK: 0x12, evdev: 2,  xkbName: "AE01"),
        KeyMapping(macVK: 0x13, evdev: 3,  xkbName: "AE02"),
        KeyMapping(macVK: 0x14, evdev: 4,  xkbName: "AE03"),
        KeyMapping(macVK: 0x15, evdev: 5,  xkbName: "AE04"),
        KeyMapping(macVK: 0x17, evdev: 6,  xkbName: "AE05"),
        KeyMapping(macVK: 0x16, evdev: 7,  xkbName: "AE06"),
        KeyMapping(macVK: 0x1A, evdev: 8,  xkbName: "AE07"),
        KeyMapping(macVK: 0x1C, evdev: 9,  xkbName: "AE08"),
        KeyMapping(macVK: 0x19, evdev: 10, xkbName: "AE09"),
        KeyMapping(macVK: 0x1D, evdev: 11, xkbName: "AE10"),
        KeyMapping(macVK: 0x1B, evdev: 12, xkbName: "AE11"),
        KeyMapping(macVK: 0x18, evdev: 13, xkbName: "AE12"),
        // Top alpha row (QWERTY physical positions)
        KeyMapping(macVK: 0x0C, evdev: 16, xkbName: "AD01"), // Q
        KeyMapping(macVK: 0x0D, evdev: 17, xkbName: "AD02"), // W
        KeyMapping(macVK: 0x0E, evdev: 18, xkbName: "AD03"), // E
        KeyMapping(macVK: 0x0F, evdev: 19, xkbName: "AD04"), // R
        KeyMapping(macVK: 0x11, evdev: 20, xkbName: "AD05"), // T
        KeyMapping(macVK: 0x10, evdev: 21, xkbName: "AD06"), // Y
        KeyMapping(macVK: 0x20, evdev: 22, xkbName: "AD07"), // U
        KeyMapping(macVK: 0x22, evdev: 23, xkbName: "AD08"), // I
        KeyMapping(macVK: 0x1F, evdev: 24, xkbName: "AD09"), // O
        KeyMapping(macVK: 0x23, evdev: 25, xkbName: "AD10"), // P
        KeyMapping(macVK: 0x21, evdev: 26, xkbName: "AD11"), // [
        KeyMapping(macVK: 0x1E, evdev: 27, xkbName: "AD12"), // ]
        KeyMapping(macVK: 0x2A, evdev: 43, xkbName: "BKSL"), // backslash
        // Home row
        KeyMapping(macVK: 0x00, evdev: 30, xkbName: "AC01"), // A
        KeyMapping(macVK: 0x01, evdev: 31, xkbName: "AC02"), // S
        KeyMapping(macVK: 0x02, evdev: 32, xkbName: "AC03"), // D
        KeyMapping(macVK: 0x03, evdev: 33, xkbName: "AC04"), // F
        KeyMapping(macVK: 0x05, evdev: 34, xkbName: "AC05"), // G
        KeyMapping(macVK: 0x04, evdev: 35, xkbName: "AC06"), // H
        KeyMapping(macVK: 0x26, evdev: 36, xkbName: "AC07"), // J
        KeyMapping(macVK: 0x28, evdev: 37, xkbName: "AC08"), // K
        KeyMapping(macVK: 0x25, evdev: 38, xkbName: "AC09"), // L
        KeyMapping(macVK: 0x29, evdev: 39, xkbName: "AC10"), // ;
        KeyMapping(macVK: 0x27, evdev: 40, xkbName: "AC11"), // '
        // Bottom alpha row
        KeyMapping(macVK: 0x0A, evdev: 86, xkbName: "LSGT"), // ISO extra key
        KeyMapping(macVK: 0x06, evdev: 44, xkbName: "AB01"), // Z
        KeyMapping(macVK: 0x07, evdev: 45, xkbName: "AB02"), // X
        KeyMapping(macVK: 0x08, evdev: 46, xkbName: "AB03"), // C
        KeyMapping(macVK: 0x09, evdev: 47, xkbName: "AB04"), // V
        KeyMapping(macVK: 0x0B, evdev: 48, xkbName: "AB05"), // B
        KeyMapping(macVK: 0x2D, evdev: 49, xkbName: "AB06"), // N
        KeyMapping(macVK: 0x2E, evdev: 50, xkbName: "AB07"), // M
        KeyMapping(macVK: 0x2B, evdev: 51, xkbName: "AB08"), // ,
        KeyMapping(macVK: 0x2F, evdev: 52, xkbName: "AB09"), // .
        KeyMapping(macVK: 0x2C, evdev: 53, xkbName: "AB10"), // /
    ]

    // Complete macOS keyCode -> Linux evdev lookup table (printable + control + navigation + function + modifiers)
    public static let macToEvdev: [UInt16: UInt32] = {
        var map: [UInt16: UInt32] = [:]
        for m in printableMappings {
            map[m.macVK] = m.evdev
        }
        // Control & editing keys
        map[0x35] = 1   // Escape
        map[0x33] = 14  // Backspace
        map[0x30] = 15  // Tab
        map[0x24] = 28  // Return
        map[0x31] = 57  // Space
        map[0x75] = 111 // Forward Delete
        map[0x73] = 102 // Home
        map[0x77] = 107 // End
        map[0x74] = 104 // Page Up
        map[0x79] = 109 // Page Down
        map[0x7E] = 103 // Up
        map[0x7D] = 108 // Down
        map[0x7B] = 105 // Left
        map[0x7C] = 106 // Right
        // Function keys
        map[0x7A] = 59  // F1
        map[0x78] = 60  // F2
        map[0x63] = 61  // F3
        map[0x76] = 62  // F4
        map[0x60] = 63  // F5
        map[0x61] = 64  // F6
        map[0x62] = 65  // F7
        map[0x64] = 66  // F8
        map[0x65] = 67  // F9
        map[0x6D] = 68  // F10
        map[0x67] = 87  // F11
        map[0x6F] = 88  // F12
        // Modifiers
        map[0x38] = 42  // Left Shift
        map[0x3C] = 54  // Right Shift
        map[0x39] = 58  // Caps Lock
        map[0x3B] = 29  // Left Control
        map[0x3E] = 97  // Right Control
        // Map BOTH macOS Option keys to KEY_RIGHTALT (100 = ISO_Level3_Shift / AltGr)
        // so Option+a -> ä, Option+o -> ö, Option+u -> ü, Option+s -> ß works effortlessly!
        map[0x3A] = 100 // Left Option -> ISO_Level3_Shift (AltGr)
        map[0x3D] = 100 // Right Option -> ISO_Level3_Shift (AltGr)
        map[0x37] = 125 // Left Command -> Super_L
        map[0x36] = 126 // Right Command -> Super_R
        return map
    }()

    /// Convert NSEvent modifier flags into XKB depressed/locked modifier bitmasks matching our generated keymap.
    /// Bits: Shift=0 (1), Lock=1 (2), Control=2 (4), Mod1/Alt=3 (8), Mod4/Super=6 (64), Mod5/Level3(Option)=7 (128).
    public static func xkbModifiers(from flags: NSEvent.ModifierFlags) -> (depressed: UInt32, locked: UInt32) {
        var dep: UInt32 = 0
        var locked: UInt32 = 0
        if flags.contains(.shift) { dep |= (1 << 0) }
        if flags.contains(.capsLock) { locked |= (1 << 1) }
        if flags.contains(.control) { dep |= (1 << 2) }
        if flags.contains(.command) { dep |= (1 << 6) }
        if flags.contains(.option) { dep |= (1 << 7) } // Mod5 = ISO_Level3_Shift (AltGr)
        return (dep, locked)
    }

    /// Generates a complete, NUL-terminated XKB v1 keymap string tailored to the active macOS layout
    /// (e.g. `AltGr WEur v1.6`) or explicit `de-us` layout.
    public static func generateKeymap(layout: MLTKeyboardLayout = .auto) -> Data {
        let uchrData: Data? = (layout == .auto) ? activeMacKeyboardLayoutData() : nil
        let keyboardType = UInt32(LMGetKbdType())

        var symbolLines: [String] = []
        for m in printableMappings {
            let syms: [String]
            if let uchrData {
                let s0 = translateMacKey(uchrData: uchrData, keyCode: m.macVK, modifiers: 0, kbdType: keyboardType)
                let s1 = translateMacKey(uchrData: uchrData, keyCode: m.macVK, modifiers: UInt32(shiftKey >> 8), kbdType: keyboardType)
                let s2 = translateMacKey(uchrData: uchrData, keyCode: m.macVK, modifiers: UInt32(optionKey >> 8), kbdType: keyboardType)
                let s3 = translateMacKey(uchrData: uchrData, keyCode: m.macVK, modifiers: UInt32((shiftKey | optionKey) >> 8), kbdType: keyboardType)
                syms = [
                    xkbKeysym(for: s0, fallback: fallbackDeUSSyms(m.xkbName)[0]),
                    xkbKeysym(for: s1, fallback: fallbackDeUSSyms(m.xkbName)[1]),
                    xkbKeysym(for: s2, fallback: fallbackDeUSSyms(m.xkbName)[2]),
                    xkbKeysym(for: s3, fallback: fallbackDeUSSyms(m.xkbName)[3])
                ]
            } else {
                syms = fallbackDeUSSyms(m.xkbName)
            }
            symbolLines.append("        key <\(m.xkbName)> { [ \(syms[0]), \(syms[1]), \(syms[2]), \(syms[3]) ] };")
        }

        let keymap = """
        xkb_keymap {
            xkb_keycodes "evdev+mlt" {
                minimum = 8;
                maximum = 255;
                <ESC>  = 9;
                <AE01> = 10; <AE02> = 11; <AE03> = 12; <AE04> = 13; <AE05> = 14;
                <AE06> = 15; <AE07> = 16; <AE08> = 17; <AE09> = 18; <AE10> = 19;
                <AE11> = 20; <AE12> = 21; <BKSP> = 22;
                <TAB>  = 23;
                <AD01> = 24; <AD02> = 25; <AD03> = 26; <AD04> = 27; <AD05> = 28;
                <AD06> = 29; <AD07> = 30; <AD08> = 31; <AD09> = 32; <AD10> = 33;
                <AD11> = 34; <AD12> = 35; <RTRN> = 36;
                <LCTL> = 37;
                <AC01> = 38; <AC02> = 39; <AC03> = 40; <AC04> = 41; <AC05> = 42;
                <AC06> = 43; <AC07> = 44; <AC08> = 45; <AC09> = 46; <AC10> = 47;
                <AC11> = 48; <TLDE> = 49;
                <LFSH> = 50; <BKSL> = 51;
                <AB01> = 52; <AB02> = 53; <AB03> = 54; <AB04> = 55; <AB05> = 56;
                <AB06> = 57; <AB07> = 58; <AB08> = 59; <AB09> = 60; <AB10> = 61;
                <RTSH> = 62;
                <LALT> = 64; <SPCE> = 65; <CAPS> = 66;
                <FK01> = 67; <FK02> = 68; <FK03> = 69; <FK04> = 70; <FK05> = 71;
                <FK06> = 72; <FK07> = 73; <FK08> = 74; <FK09> = 75; <FK10> = 76;
                <LSGT> = 94;
                <FK11> = 95; <FK12> = 96;
                <RCTL> = 105;
                <RALT> = 108;
                <HOME> = 110; <UP>   = 111; <PGUP> = 112;
                <LEFT> = 113; <RGHT> = 114;
                <END>  = 115; <DOWN> = 116; <PGDN> = 117;
                <DELE> = 119;
                <LWIN> = 133; <RWIN> = 134;
            };

            xkb_types "complete" {
                virtual_modifiers LevelThree, Alt, Super;

                type "ONE_LEVEL" {
                    modifiers = none;
                    level_name[Level1] = "Any";
                };
                type "TWO_LEVEL" {
                    modifiers = Shift;
                    map[Shift] = Level2;
                    level_name[Level1] = "Base";
                    level_name[Level2] = "Shift";
                };
                type "FOUR_LEVEL_ALPHABETIC" {
                    modifiers = Shift + Lock + LevelThree;
                    map[Shift] = Level2;
                    map[Lock] = Level2;
                    map[LevelThree] = Level3;
                    map[Shift+LevelThree] = Level4;
                    map[Lock+LevelThree] = Level4;
                    map[Shift+Lock+LevelThree] = Level3;
                    level_name[Level1] = "Base";
                    level_name[Level2] = "Shift";
                    level_name[Level3] = "AltGr";
                    level_name[Level4] = "Shift AltGr";
                };
            };

            xkb_compatibility "complete" {
                virtual_modifiers LevelThree, Alt, Super;
                interpret ISO_Level3_Shift+AnyOf(all) {
                    virtualModifier = LevelThree;
                    action = SetMods(modifiers=LevelThree,clearLocks);
                };
                interpret ISO_Level3_Shift {
                    action = SetMods(modifiers=LevelThree,clearLocks);
                };
                interpret Shift_L+AnyOf(all) { action = SetMods(modifiers=Shift,clearLocks); };
                interpret Shift_R+AnyOf(all) { action = SetMods(modifiers=Shift,clearLocks); };
                interpret Control_L+AnyOf(all) { action = SetMods(modifiers=Control,clearLocks); };
                interpret Control_R+AnyOf(all) { action = SetMods(modifiers=Control,clearLocks); };
                interpret Caps_Lock { action = LockMods(modifiers=Lock); };
                interpret Super_L+AnyOf(all) {
                    virtualModifier = Super;
                    action = SetMods(modifiers=Super,clearLocks);
                };
                interpret Super_R+AnyOf(all) {
                    virtualModifier = Super;
                    action = SetMods(modifiers=Super,clearLocks);
                };
                interpret Any+AnyOf(all) { action = SetMods(modifiers=modMapMods,clearLocks); };
            };

            xkb_symbols "mlt_de_us" {
                name[group1]="MacLinuxSubsystem (US / AltGr DE)";
                key.type = "FOUR_LEVEL_ALPHABETIC";
        \(symbolLines.joined(separator: "\n"))

                key <ESC>  { type="ONE_LEVEL", [ Escape ] };
                key <BKSP> { type="ONE_LEVEL", [ BackSpace ] };
                key <TAB>  { type="TWO_LEVEL", [ Tab, ISO_Left_Tab ] };
                key <RTRN> { type="ONE_LEVEL", [ Return ] };
                key <SPCE> { type="ONE_LEVEL", [ space ] };
                key <DELE> { type="ONE_LEVEL", [ Delete ] };
                key <HOME> { type="ONE_LEVEL", [ Home ] };
                key <END>  { type="ONE_LEVEL", [ End ] };
                key <PGUP> { type="ONE_LEVEL", [ Prior ] };
                key <PGDN> { type="ONE_LEVEL", [ Next ] };
                key <UP>   { type="ONE_LEVEL", [ Up ] };
                key <DOWN> { type="ONE_LEVEL", [ Down ] };
                key <LEFT> { type="ONE_LEVEL", [ Left ] };
                key <RGHT> { type="ONE_LEVEL", [ Right ] };
                key <FK01> { type="ONE_LEVEL", [ F1 ] };
                key <FK02> { type="ONE_LEVEL", [ F2 ] };
                key <FK03> { type="ONE_LEVEL", [ F3 ] };
                key <FK04> { type="ONE_LEVEL", [ F4 ] };
                key <FK05> { type="ONE_LEVEL", [ F5 ] };
                key <FK06> { type="ONE_LEVEL", [ F6 ] };
                key <FK07> { type="ONE_LEVEL", [ F7 ] };
                key <FK08> { type="ONE_LEVEL", [ F8 ] };
                key <FK09> { type="ONE_LEVEL", [ F9 ] };
                key <FK10> { type="ONE_LEVEL", [ F10 ] };
                key <FK11> { type="ONE_LEVEL", [ F11 ] };
                key <FK12> { type="ONE_LEVEL", [ F12 ] };

                key <LFSH> { type="ONE_LEVEL", [ Shift_L ] };
                key <RTSH> { type="ONE_LEVEL", [ Shift_R ] };
                key <CAPS> { type="ONE_LEVEL", [ Caps_Lock ] };
                key <LCTL> { type="ONE_LEVEL", [ Control_L ] };
                key <RCTL> { type="ONE_LEVEL", [ Control_R ] };
                key <LALT> { type="ONE_LEVEL", [ Alt_L ] };
                key <RALT> { type="ONE_LEVEL", [ ISO_Level3_Shift ] };
                key <LWIN> { type="ONE_LEVEL", [ Super_L ] };
                key <RWIN> { type="ONE_LEVEL", [ Super_R ] };

                modifier_map Shift   { <LFSH>, <RTSH> };
                modifier_map Lock    { <CAPS> };
                modifier_map Control { <LCTL>, <RCTL> };
                modifier_map Mod1    { <LALT> };
                modifier_map Mod4    { <LWIN>, <RWIN> };
                modifier_map Mod5    { <RALT> };
            };
        };
        """
        var data = Data(keymap.utf8)
        data.append(0) // XKB keymap sent via memfd MUST be NUL-terminated
        return data
    }

    // MARK: - Carbon UCKeyTranslate introspection of active macOS keyboard layout

    private static func activeMacKeyboardLayoutData() -> Data? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else {
            return nil
        }
        guard let rawPtr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        let cfData = Unmanaged<CFData>.fromOpaque(rawPtr).takeUnretainedValue()
        return cfData as Data
    }

    private static func translateMacKey(uchrData: Data, keyCode: UInt16, modifiers: UInt32, kbdType: UInt32) -> UnicodeScalar? {
        var deadKeyState: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var actualLen: Int = 0

        let status = uchrData.withUnsafeBytes { rawBuf -> OSStatus in
            guard let ptr = rawBuf.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else {
                return -1
            }
            return UCKeyTranslate(
                ptr,
                keyCode,
                UInt16(kUCKeyActionDisplay),
                modifiers,
                kbdType,
                OptionBits(kUCKeyTranslateNoDeadKeysMask),
                &deadKeyState,
                chars.count,
                &actualLen,
                &chars
            )
        }
        guard status == noErr, actualLen > 0 else { return nil }
        let str = String(utf16CodeUnits: chars, count: actualLen)
        guard let scalar = str.unicodeScalars.first, scalar.value >= 0x20 else { return nil }
        return scalar
    }

    private static func xkbKeysym(for scalar: UnicodeScalar?, fallback: String) -> String {
        guard let s = scalar else { return fallback }
        let v = s.value
        if v >= 0x20 && v <= 0x7E {
            return asciiXKBName(v) ?? String(format: "U%04X", v)
        }
        // Standard XKB Unicode keysym format (U00E4 = ä, U00F6 = ö, U00FC = ü, U00DF = ß, U20AC = €)
        return String(format: "U%04X", v)
    }

    private static func asciiXKBName(_ v: UInt32) -> String? {
        if (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A) {
            return String(UnicodeScalar(v)!)
        }
        switch v {
        case 0x20: return "space"
        case 0x21: return "exclam"
        case 0x22: return "quotedbl"
        case 0x23: return "numbersign"
        case 0x24: return "dollar"
        case 0x25: return "percent"
        case 0x26: return "ampersand"
        case 0x27: return "apostrophe"
        case 0x28: return "parenleft"
        case 0x29: return "parenright"
        case 0x2A: return "asterisk"
        case 0x2B: return "plus"
        case 0x2C: return "comma"
        case 0x2D: return "minus"
        case 0x2E: return "period"
        case 0x2F: return "slash"
        case 0x3A: return "colon"
        case 0x3B: return "semicolon"
        case 0x3C: return "less"
        case 0x3D: return "equal"
        case 0x3E: return "greater"
        case 0x3F: return "question"
        case 0x40: return "at"
        case 0x5B: return "bracketleft"
        case 0x5C: return "backslash"
        case 0x5D: return "bracketright"
        case 0x5E: return "asciicircum"
        case 0x5F: return "underscore"
        case 0x60: return "grave"
        case 0x7B: return "braceleft"
        case 0x7C: return "bar"
        case 0x7D: return "braceright"
        case 0x7E: return "asciitilde"
        default: return nil
        }
    }

    /// Clean built-in US + German AltGr (`de-us` / EurKEY-style) fallback:
    /// Alt/Option + a -> ä, o -> ö, u -> ü, s -> ß, e -> €, Shift+Option -> Ä/Ö/Ü/ẞ.
    private static func fallbackDeUSSyms(_ key: String) -> [String] {
        switch key {
        case "TLDE": return ["grave", "asciitilde", "grave", "asciitilde"]
        case "AE01": return ["1", "exclam", "exclamdown", "onesuperior"]
        case "AE02": return ["2", "at", "twosuperior", "NoSymbol"]
        case "AE03": return ["3", "numbersign", "threesuperior", "section"]
        case "AE04": return ["4", "dollar", "U20AC", "sterling"]
        case "AE05": return ["5", "percent", "U20AC", "NoSymbol"]
        case "AE06": return ["6", "asciicircum", "NoSymbol", "NoSymbol"]
        case "AE07": return ["7", "ampersand", "NoSymbol", "NoSymbol"]
        case "AE08": return ["8", "asterisk", "degree", "NoSymbol"]
        case "AE09": return ["9", "parenleft", "NoSymbol", "NoSymbol"]
        case "AE10": return ["0", "parenright", "degree", "NoSymbol"]
        case "AE11": return ["minus", "underscore", "endash", "emdash"]
        case "AE12": return ["equal", "plus", "multiply", "division"]
        case "AD01": return ["q", "Q", "at", "NoSymbol"]
        case "AD02": return ["w", "W", "NoSymbol", "NoSymbol"]
        case "AD03": return ["e", "E", "U20AC", "U20AC"]         // Alt+e -> €
        case "AD04": return ["r", "R", "registered", "NoSymbol"]
        case "AD05": return ["t", "T", "NoSymbol", "NoSymbol"]
        case "AD06": return ["y", "Y", "U00FC", "U00DC"]
        case "AD07": return ["u", "U", "U00FC", "U00DC"]         // Alt+u -> ü, Shift+Alt+u -> Ü
        case "AD08": return ["i", "I", "NoSymbol", "NoSymbol"]
        case "AD09": return ["o", "O", "U00F6", "U00D6"]         // Alt+o -> ö, Shift+Alt+o -> Ö
        case "AD10": return ["p", "P", "NoSymbol", "NoSymbol"]
        case "AD11": return ["bracketleft", "braceleft", "guillemotleft", "NoSymbol"]
        case "AD12": return ["bracketright", "braceright", "guillemotright", "NoSymbol"]
        case "BKSL": return ["backslash", "bar", "NoSymbol", "NoSymbol"]
        case "AC01": return ["a", "A", "U00E4", "U00C4"]         // Alt+a -> ä, Shift+Alt+a -> Ä
        case "AC02": return ["s", "S", "U00DF", "U1E9E"]         // Alt+s -> ß, Shift+Alt+s -> ẞ
        case "AC03": return ["d", "D", "NoSymbol", "NoSymbol"]
        case "AC04": return ["f", "F", "NoSymbol", "NoSymbol"]
        case "AC05": return ["g", "G", "NoSymbol", "NoSymbol"]
        case "AC06": return ["h", "H", "NoSymbol", "NoSymbol"]
        case "AC07": return ["j", "J", "NoSymbol", "NoSymbol"]
        case "AC08": return ["k", "K", "NoSymbol", "NoSymbol"]
        case "AC09": return ["l", "L", "NoSymbol", "NoSymbol"]
        case "AC10": return ["semicolon", "colon", "NoSymbol", "NoSymbol"]
        case "AC11": return ["apostrophe", "quotedbl", "NoSymbol", "NoSymbol"]
        case "LSGT": return ["less", "greater", "bar", "NoSymbol"]
        case "AB01": return ["z", "Z", "NoSymbol", "NoSymbol"]
        case "AB02": return ["x", "X", "NoSymbol", "NoSymbol"]
        case "AB03": return ["c", "C", "copyright", "cent"]
        case "AB04": return ["v", "V", "NoSymbol", "NoSymbol"]
        case "AB05": return ["b", "B", "NoSymbol", "NoSymbol"]
        case "AB06": return ["n", "N", "NoSymbol", "NoSymbol"]
        case "AB07": return ["m", "M", "mu", "NoSymbol"]
        case "AB08": return ["comma", "less", "NoSymbol", "NoSymbol"]
        case "AB09": return ["period", "greater", "ellipsis", "NoSymbol"]
        case "AB10": return ["slash", "question", "questiondown", "NoSymbol"]
        default:     return ["NoSymbol", "NoSymbol", "NoSymbol", "NoSymbol"]
        }
    }
}
