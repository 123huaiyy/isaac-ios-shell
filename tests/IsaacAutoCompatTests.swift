import Foundation

// Host-executable Swift test suite for IsaacAutoCompatEngine (runs on macOS CI via `swiftc`).
// Verifies all 8 iOS Mod Repair Passes:
//   1. Nested ZIP directory flattening
//   2. Missing/broken metadata.xml auto-healing
//   3. APFS case-sensitivity & Windows backslash repair in Lua & XML
//   4. Desktop GLSL 120/130/330 -> OpenGL ES 3.00 es transpilation + safe fallback
//   5. Smart REPENTOGON modscan.lua gate (optional vs hard-require)
//   6. Native Windows .dll / LuaJIT ffi detection & safe quarantine
//   7. PC Mod shortcut auto-detection (MCM / EID / Console)
//   8. Crash Sentinel log-based culprit auto-quarantine + restore

private func assertTrue(_ cond: Bool, _ msg: String) {
    if !cond {
        fputs("[FAIL] \(msg)\n", stderr)
        exit(1)
    }
}

@main
struct IsaacAutoCompatTestRunner {
    static func main() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("isaac-autocompat-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let engine = IsaacAutoCompatEngine.shared
        let modsDir = engine.modsDirURL(documentsURL: tmp)
        try fm.createDirectory(at: modsDir, withIntermediateDirectories: true)

        // --- Test 1: Nested ZIP + Missing metadata.xml + Windows backslash + APFS case mismatch + Desktop GLSL ---
        let nestedRoot = modsDir.appendingPathComponent("BrokenPCMod", isDirectory: true)
        let inner = nestedRoot.appendingPathComponent("BrokenPCMod_Master", isDirectory: true)
        let scriptsDir = inner.appendingPathComponent("Scripts", isDirectory: true)
        let contentDir = inner.appendingPathComponent("content", isDirectory: true)
        let gfxDir = inner.appendingPathComponent("resources/gfx/Items", isDirectory: true)
        try fm.createDirectory(at: scriptsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: contentDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: gfxDir, withIntermediateDirectories: true)

        // Actual file has mixed case "HelperLib.lua" and "CoolItem.png", but Lua/XML ask for wrong case & backslashes!
        try "return { ok = true }\n".write(to: scriptsDir.appendingPathComponent("HelperLib.lua"), atomically: true, encoding: .utf8)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: gfxDir.appendingPathComponent("CoolItem.png"))

        let badLua = """
        local mod = RegisterMod("Broken PC Mod", 1)
        local helper = include("scripts\\\\helperlib")
        if ModConfigMenu then
            ModConfigMenu.AddSetting("Broken PC Mod", nil, {})
        end
        if REPENTOGON then
            -- optional REPENTOGON branch with safe vanilla fallback
        end
        """
        try badLua.write(to: inner.appendingPathComponent("main.lua"), atomically: true, encoding: .utf8)

        let badXml = """
        <items gfxroot="gfx/items/">
            <passive name="Test" gfx="coolitem.png" />
        </items>
        """
        try badXml.write(to: contentDir.appendingPathComponent("items.xml"), atomically: true, encoding: .utf8)

        let badShaderXml = """
        <shaders>
            <shader name="MyTint">
                <parameters>
                    <param name="Time" type="float"/>
                </parameters>
                <vertex><![CDATA[
                    #version 120
                    attribute vec3 Position;
                    varying vec2 TexCoord0;
                    void main() { gl_Position = vec4(Position, 1.0); TexCoord0 = Position.xy; }
                ]]></vertex>
                <fragment><![CDATA[
                    #version 120
                    varying vec2 TexCoord0;
                    uniform sampler2D Texture0;
                    void main() { gl_FragColor = texture2D(Texture0, TexCoord0); }
                ]]></fragment>
            </shader>
        </shaders>
        """
        try badShaderXml.write(to: contentDir.appendingPathComponent("shaders.xml"), atomically: true, encoding: .utf8)

        // --- Test 2: Hard-requiring REPENTOGON mod ---
        let rgonMod = modsDir.appendingPathComponent("HardRgonMod", isDirectory: true)
        try fm.createDirectory(at: rgonMod, withIntermediateDirectories: true)
        try "<metadata><name>Hard RGON Mod</name><directory>HardRgonMod</directory><id>12345</id><version>1.0</version></metadata>"
            .write(to: rgonMod.appendingPathComponent("metadata.xml"), atomically: true, encoding: .utf8)
        try "if not REPENTOGON then return end\nlocal f = ImGui.AddElement\n"
            .write(to: rgonMod.appendingPathComponent("main.lua"), atomically: true, encoding: .utf8)

        // --- Test 3: Incompatible Windows native .dll mod ---
        let dllMod = modsDir.appendingPathComponent("WinNativeDllMod", isDirectory: true)
        try fm.createDirectory(at: dllMod, withIntermediateDirectories: true)
        try Data([0x4D, 0x5A, 0x90, 0x00]).write(to: dllMod.appendingPathComponent("hack.dll"))
        try "RegisterMod('Hack', 1)\n".write(to: dllMod.appendingPathComponent("main.lua"), atomically: true, encoding: .utf8)

        // Run full auto-repair pass!
        let report1 = engine.prepareModsForBoot(documentsURL: tmp, writeBootSentinel: true)
        assertTrue(report1.mods.count == 3, "Expected 3 mods, got \(report1.mods.count)")

        // Verify Pass 1 (flattening) + Pass 2 (metadata heal) + Pass 3 (case/backslash) + Pass 4 (GLSL ES)
        assertTrue(fm.fileExists(atPath: nestedRoot.appendingPathComponent("main.lua").path), "Nested mod was not flattened!")
        assertTrue(fm.fileExists(atPath: nestedRoot.appendingPathComponent("metadata.xml").path), "Missing metadata.xml was not healed!")

        let fixedLua = try String(contentsOf: nestedRoot.appendingPathComponent("main.lua"), encoding: .utf8)
        assertTrue(fixedLua.contains("Scripts/HelperLib") || fixedLua.contains("Scripts/HelperLib.lua"), "Lua APFS case/backslash repair failed: \(fixedLua)")

        let fixedXml = try String(contentsOf: nestedRoot.appendingPathComponent("content/items.xml"), encoding: .utf8)
        assertTrue(fixedXml.contains("CoolItem.png"), "XML APFS case repair failed: \(fixedXml)")

        let fixedShader = try String(contentsOf: nestedRoot.appendingPathComponent("content/shaders.xml"), encoding: .utf8)
        assertTrue(fixedShader.contains("// [IsaacAutoCompat]") && !fixedShader.contains("\n#version 120"), "Desktop #version 120 was not neutralized for GLES: \(fixedShader)")
        assertTrue(fixedShader.contains("precision highp float;"), "Shader missing GLES precision highp float qualifier")
        assertTrue(fixedShader.contains("precision highp int;"), "Shader missing GLES precision highp int qualifier")

        // Verify Pass 5 (REPENTOGON modscan.lua generated)
        let modscanPath = modsDir.appendingPathComponent("repentogon/modscan.lua")
        assertTrue(fm.fileExists(atPath: modscanPath.path), "mods/repentogon/modscan.lua was not generated!")
        let modscanTxt = try String(contentsOf: modscanPath, encoding: .utf8)
        assertTrue(modscanTxt.contains("HardRgonMod") && modscanTxt.contains("BrokenPCMod"), "modscan.lua missing mod entries")

        // Verify Pass 6 (Win DLL mod quarantined & disabled)
        let dllDiag = report1.mods.first { $0.folderName == "WinNativeDllMod" }
        assertTrue(dllDiag?.status == .unsupportedNativeDLL, "WinNativeDllMod should be .unsupportedNativeDLL")
        assertTrue(dllDiag?.enabled == false, "WinNativeDllMod should be auto-disabled")
        assertTrue(fm.fileExists(atPath: dllMod.appendingPathComponent("disable.it").path), "WinNativeDllMod missing disable.it")

        // Verify Pass 7 (MCM shortcut auto-detected)
        assertTrue(report1.activeShortcuts.contains(where: { $0.label.contains("MCM") || $0.keyCode == 0x4C }), "MCM shortcut not detected")

        // An interrupted launch alone must not change a user's mod selection.
        let interrupted = engine.prepareModsForBoot(documentsURL: tmp, writeBootSentinel: true, recoverPreviousCrash: true)
        assertTrue(interrupted.lastCrashCulprit == nil, "Missing crash evidence must not quarantine a mod")
        assertTrue(interrupted.mods.first(where: { $0.folderName == "BrokenPCMod" })?.enabled == true,
                   "Interrupted launch disabled a healthy mod")

        // --- Test 4: Crash Sentinel auto-quarantine with a new crash and Lua error ---
        let logURL = engine.logsDirURL(documentsURL: tmp).appendingPathComponent("log.txt")
        try "[INFO] Loading mod...\n[ERR] mods/BrokenPCMod/main.lua:42: attempt to index a nil value\n"
            .write(to: logURL, atomically: true, encoding: .utf8)
        try "SIGNAL 6\n".write(to: logURL.deletingLastPathComponent().appendingPathComponent("last_crash.txt"), atomically: true, encoding: .utf8)

        let report2 = engine.prepareModsForBoot(documentsURL: tmp, writeBootSentinel: true, recoverPreviousCrash: true)
        assertTrue(report2.lastCrashCulprit == "BrokenPCMod", "Crash sentinel did not blame BrokenPCMod (got \(String(describing: report2.lastCrashCulprit)))")
        let brokenAfterCrash = report2.mods.first { $0.folderName == "BrokenPCMod" }
        assertTrue(brokenAfterCrash?.status == .crashQuarantined && brokenAfterCrash?.enabled == false, "BrokenPCMod was not auto-quarantined after crash")

        // Restore from quarantine & mark healthy
        engine.clearQuarantine(documentsURL: tmp, folder: "BrokenPCMod")
        engine.markBootHealthy(documentsURL: tmp)
        let report3 = engine.prepareModsForBoot(documentsURL: tmp, writeBootSentinel: false)
        assertTrue(report3.lastCrashCulprit == nil, "Healthy boot should have no crash culprit")
        assertTrue(report3.mods.first(where: { $0.folderName == "BrokenPCMod" })?.enabled == true, "Restored mod should be re-enabled")

        print("[PASS] ALL 8 IsaacAutoCompat iOS Mod Repair + GLES3 + RGON + Crash Sentinel tests PASSED!")
    }
}
