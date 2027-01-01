import Foundation

/// Works out what each file on the phone is, and what to call the copy.
enum Filing {
    /// What to call the copy of a file, or nil for Apple's working files
    /// behind an edit, which are no use without the phone.
    static func name(_ f: PhoneFile) -> String? {
        let parts = f.path.split(separator: "/").map(String.init)
        guard !f.name.hasPrefix(".") else { return nil }
        guard parts.starts(with: ["PhotoData", "Mutations"]) else { return f.name }
        // PhotoData/Mutations/DCIM/100APPLE/IMG_0001/Adjustments/FullSizeRender.heic
        // is the edited version of DCIM/100APPLE/IMG_0001.HEIC.
        let ext = (f.name as NSString).pathExtension
        guard parts.count >= 6, (f.name as NSString).deletingPathExtension == "FullSizeRender" else { return nil }
        return parts[parts.count - 3] + "-edited" + (ext.isEmpty ? "" : "." + ext)
    }

    /// The photo a name belongs to: "IMG_E1234.JPG", "IMG_1234-edited.HEIC"
    /// and "IMG_1234.MOV" all belong to "IMG_1234".
    static func baseStem(_ name: String) -> String {
        var stem = (name as NSString).deletingPathExtension
        if stem.hasSuffix("-edited") { stem.removeLast("-edited".count) }
        return stem.replacing(#/^(.*_)[EO](\d+)$/#) { String($0.1) + String($0.2) }
    }

    /// "IMG_0001.HEIC" with number 2 → "IMG_0001 (2).HEIC".
    static func numbered(_ name: String, _ n: Int) -> String { n == 1 ? name : tagged(name, " (\(n))") }

    static func tagged(_ name: String, _ tag: String) -> String {
        let ns = name as NSString
        let ext = ns.pathExtension
        return ns.deletingPathExtension + tag + (ext.isEmpty ? "" : "." + ext)
    }

    /// What to try calling a copy when `name` is taken, for the 2nd try onwards:
    /// "IMG_0001 v2.HEIC", or "IMG_0001_original.HEIC" if it's the untouched
    /// original of an edited copy called `name`.
    static func spare(_ name: String, _ attempt: Int, original: Bool) -> String {
        guard original else { return tagged(name, " v\(attempt)") }
        let plain = name.replacing(#/_original( v\d+)?(?=(\.[^.]*)?$)/#, with: "")
        return tagged(plain, "_original" + (attempt == 2 ? "" : " v\(attempt - 1)"))
    }

    /// Undoes `numbered` and `spare`: which photo a saved name belongs
    /// to, and the number it was given.
    static func parse(saved: String) -> (base: String, number: Int) {
        var stem = (saved as NSString).deletingPathExtension
        if let m = stem.firstMatch(of: #/( v\d+|_original)+$/#) { stem.removeSubrange(m.range) }
        var n = 1
        if let m = stem.firstMatch(of: #/ \((\d+)\)$/#), let k = Int(m.1) { n = k; stem.removeSubrange(m.range) }
        return (baseStem(stem + ".x").lowercased(), n)
    }
}
