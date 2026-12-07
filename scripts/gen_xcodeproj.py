#!/usr/bin/env python3
"""Generate a clean, deterministic Xcode 16 project (Isaac.xcodeproj) for genuine
`xcodebuild archive` iOS ARM64 builds on macOS CI."""
from __future__ import annotations

import hashlib
from pathlib import Path


def uid(key: str) -> str:
    return hashlib.md5(key.encode("utf-8")).hexdigest()[:24].upper()


def pb_str(s: str) -> str:
    if s and all(c.isalnum() or c in "._/$" for c in s):
        return s
    escaped = s.replace("\\", "\\\\").replace('"', '\\"')
    return f'"{escaped}"'


def file_type_for(path: Path) -> str:
    ext = path.suffix.lower()
    return {
        ".swift": "sourcecode.swift",
        ".m": "sourcecode.c.objc",
        ".mm": "sourcecode.cpp.objcpp",
        ".c": "sourcecode.c.c",
        ".h": "sourcecode.c.h",
        ".storyboard": "file.storyboard",
        ".xcassets": "folder.assetcatalog",
    }.get(ext, "text")


def main() -> int:
    root = Path(__file__).resolve().parent.parent
    native_dir = root / "native"
    proj_dir = root / "Isaac.xcodeproj"
    schemes_dir = proj_dir / "xcshareddata" / "xcschemes"
    schemes_dir.mkdir(parents=True, exist_ok=True)

    # Collect sources deterministically
    source_exts = {".swift", ".m", ".mm", ".c"}
    sources = sorted(
        p.relative_to(root).as_posix()
        for p in native_dir.rglob("*")
        if p.is_file() and p.suffix.lower() in source_exts
    )
    resources = [
        "native/LaunchScreen.storyboard",
        "native/Assets.xcassets",
    ]

    id_project = uid("PBXProject:Isaac")
    id_main_group = uid("PBXGroup:Main")
    id_src_group = uid("PBXGroup:Sources")
    id_res_group = uid("PBXGroup:Resources")
    id_prod_group = uid("PBXGroup:Products")
    id_app_product = uid("PBXFileReference:Isaac.app")
    id_target = uid("PBXNativeTarget:Isaac")
    id_sources_phase = uid("PBXSourcesBuildPhase:Isaac")
    id_frameworks_phase = uid("PBXFrameworksBuildPhase:Isaac")
    id_resources_phase = uid("PBXResourcesBuildPhase:Isaac")
    id_proj_cfg_list = uid("XCConfigurationList:Project")
    id_tgt_cfg_list = uid("XCConfigurationList:Target")
    id_proj_rel = uid("XCBuildConfiguration:Project:Release")
    id_proj_dbg = uid("XCBuildConfiguration:Project:Debug")
    id_tgt_rel = uid("XCBuildConfiguration:Target:Release")
    id_tgt_dbg = uid("XCBuildConfiguration:Target:Debug")

    build_files: list[str] = []
    file_refs: list[str] = []
    src_group_children: list[str] = []
    res_group_children: list[str] = []
    src_phase_files: list[str] = []
    res_phase_files: list[str] = []

    for rel in sources:
        fref = uid(f"PBXFileReference:{rel}")
        bfile = uid(f"PBXBuildFile:{rel}")
        ftype = file_type_for(Path(rel))
        name = Path(rel).name
        file_refs.append(
            f'\t\t{fref} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = {ftype}; '
            f'name = {pb_str(name)}; path = {pb_str(rel)}; sourceTree = SOURCE_ROOT; }};'
        )
        settings = ""
        if rel.endswith((".c", ".m", ".mm")):
            settings = ' settings = {COMPILER_FLAGS = "-w"; };'
        build_files.append(
            f'\t\t{bfile} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {fref} /* {name} */;{settings} }};'
        )
        src_group_children.append(f"\t\t\t\t{fref} /* {name} */,")
        src_phase_files.append(f"\t\t\t\t{bfile} /* {name} in Sources */,")

    for rel in resources:
        fref = uid(f"PBXFileReference:{rel}")
        bfile = uid(f"PBXBuildFile:{rel}")
        ftype = file_type_for(Path(rel))
        name = Path(rel).name
        file_refs.append(
            f'\t\t{fref} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = {ftype}; '
            f'name = {pb_str(name)}; path = {pb_str(rel)}; sourceTree = SOURCE_ROOT; }};'
        )
        build_files.append(
            f'\t\t{bfile} /* {name} in Resources */ = {{isa = PBXBuildFile; fileRef = {fref} /* {name} */; }};'
        )
        res_group_children.append(f"\t\t\t\t{fref} /* {name} */,")
        res_phase_files.append(f"\t\t\t\t{bfile} /* {name} in Resources */,")

    file_refs.append(
        f'\t\t{id_app_product} /* Isaac.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; '
        f'includeInIndex = 0; path = Isaac.app; sourceTree = BUILT_PRODUCTS_DIR; }};'
    )

    common_target_settings = """\
				AD_HOC_CODE_SIGNING_ALLOWED = YES;
				ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;
				ASSETCATALOG_COMPILER_INCLUDE_ALL_APPICON_ASSETS = NO;
				CLANG_CXX_LANGUAGE_STANDARD = "gnu++17";
				CLANG_ENABLE_MODULES = YES;
				CLANG_ENABLE_OBJC_ARC = YES;
				CODE_SIGNING_ALLOWED = NO;
				CODE_SIGNING_REQUIRED = NO;
				CODE_SIGN_IDENTITY = "";
				CURRENT_PROJECT_VERSION = 12;
				DEAD_CODE_STRIPPING = YES;
				ENABLE_BITCODE = NO;
				ENABLE_USER_SCRIPT_SANDBOXING = NO;
				GCC_C_LANGUAGE_STANDARD = gnu11;
				GENERATE_INFOPLIST_FILE = NO;
				HEADER_SEARCH_PATHS = (
					"$(SRCROOT)/native",
					"$(SRCROOT)/native/workshop/SwiftSteam",
				);
				INFOPLIST_FILE = native/Info.plist;
				IPHONEOS_DEPLOYMENT_TARGET = 16.0;
				LD_RUNPATH_SEARCH_PATHS = (
					"@loader_path/Frameworks",
					"@executable_path/Frameworks",
				);
				MARKETING_VERSION = 1.9.7.20;
				OTHER_LDFLAGS = (
					"-Wl,-headerpad,0x400",
					"-framework",
					UIKit,
					"-framework",
					SwiftUI,
					"-framework",
					Foundation,
					"-framework",
					QuartzCore,
					"-framework",
					GameController,
					"-framework",
					CoreHaptics,
					"-framework",
					WebKit,
					"-framework",
					Security,
					"-framework",
					Network,
					"-framework",
					UniformTypeIdentifiers,
					"-lz",
					"-lc++",
				);
				PRODUCT_BUNDLE_IDENTIFIER = cv.o.isaac;
				PRODUCT_NAME = Isaac;
				SDKROOT = iphoneos;
				SKIP_INSTALL = NO;
				STRIP_INSTALLED_PRODUCT = NO;
				SUPPORTED_PLATFORMS = iphoneos;
				SWIFT_OBJC_BRIDGING_HEADER = native/IsaacBridgingHeader.h;
				SWIFT_VERSION = 5.0;
				TARGETED_DEVICE_FAMILY = "1,2";
				VALIDATE_PRODUCT = NO;"""

    pbxproj = f"""// !$*UTF8*$!
{{
	archiveVersion = 1;
	classes = {{
	}};
	objectVersion = 56;
	objects = {{

/* Begin PBXBuildFile section */
{chr(10).join(build_files)}
/* End PBXBuildFile section */

/* Begin PBXFileReference section */
{chr(10).join(file_refs)}
/* End PBXFileReference section */

/* Begin PBXFrameworksBuildPhase section */
		{id_frameworks_phase} /* Frameworks */ = {{
			isa = PBXFrameworksBuildPhase;
			buildActionMask = 2147483647;
			files = (
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXFrameworksBuildPhase section */

/* Begin PBXGroup section */
		{id_main_group} = {{
			isa = PBXGroup;
			children = (
				{id_src_group} /* Sources */,
				{id_res_group} /* Resources */,
				{id_prod_group} /* Products */,
			);
			sourceTree = "<group>";
		}};
		{id_src_group} /* Sources */ = {{
			isa = PBXGroup;
			children = (
{chr(10).join(src_group_children)}
			);
			name = Sources;
			sourceTree = "<group>";
		}};
		{id_res_group} /* Resources */ = {{
			isa = PBXGroup;
			children = (
{chr(10).join(res_group_children)}
			);
			name = Resources;
			sourceTree = "<group>";
		}};
		{id_prod_group} /* Products */ = {{
			isa = PBXGroup;
			children = (
				{id_app_product} /* Isaac.app */,
			);
			name = Products;
			sourceTree = "<group>";
		}};
/* End PBXGroup section */

/* Begin PBXNativeTarget section */
		{id_target} /* Isaac */ = {{
			isa = PBXNativeTarget;
			buildConfigurationList = {id_tgt_cfg_list} /* Build configuration list for PBXNativeTarget "Isaac" */;
			buildPhases = (
				{id_sources_phase} /* Sources */,
				{id_frameworks_phase} /* Frameworks */,
				{id_resources_phase} /* Resources */,
			);
			buildRules = (
			);
			dependencies = (
			);
			name = Isaac;
			productName = Isaac;
			productReference = {id_app_product} /* Isaac.app */;
			productType = "com.apple.product-type.application";
		}};
/* End PBXNativeTarget section */

/* Begin PBXProject section */
		{id_project} /* Project object */ = {{
			isa = PBXProject;
			attributes = {{
				BuildIndependentTargetsInParallel = 1;
				LastSwiftUpdateCheck = 1640;
				LastUpgradeCheck = 1640;
				TargetAttributes = {{
					{id_target} = {{
						CreatedOnToolsVersion = 16.4;
					}};
				}};
			}};
			buildConfigurationList = {id_proj_cfg_list} /* Build configuration list for PBXProject "Isaac" */;
			compatibilityVersion = "Xcode 14.0";
			developmentRegion = zh-Hans;
			hasScannedForEncodings = 0;
			knownRegions = (
				en,
				zh-Hans,
				Base,
			);
			mainGroup = {id_main_group};
			productRefGroup = {id_prod_group} /* Products */;
			projectDirPath = "";
			projectRoot = "";
			targets = (
				{id_target} /* Isaac */,
			);
		}};
/* End PBXProject section */

/* Begin PBXResourcesBuildPhase section */
		{id_resources_phase} /* Resources */ = {{
			isa = PBXResourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
{chr(10).join(res_phase_files)}
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXResourcesBuildPhase section */

/* Begin PBXSourcesBuildPhase section */
		{id_sources_phase} /* Sources */ = {{
			isa = PBXSourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
{chr(10).join(src_phase_files)}
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXSourcesBuildPhase section */

/* Begin XCBuildConfiguration section */
		{id_proj_dbg} /* Debug */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				ALWAYS_SEARCH_USER_PATHS = NO;
				CLANG_ENABLE_MODULES = YES;
				CLANG_ENABLE_OBJC_ARC = YES;
				IPHONEOS_DEPLOYMENT_TARGET = 16.0;
				SDKROOT = iphoneos;
				SWIFT_OPTIMIZATION_LEVEL = "-Onone";
			}};
			name = Debug;
		}};
		{id_proj_rel} /* Release */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				ALWAYS_SEARCH_USER_PATHS = NO;
				CLANG_ENABLE_MODULES = YES;
				CLANG_ENABLE_OBJC_ARC = YES;
				IPHONEOS_DEPLOYMENT_TARGET = 16.0;
				SDKROOT = iphoneos;
				SWIFT_COMPILATION_MODE = wholemodule;
				SWIFT_OPTIMIZATION_LEVEL = "-O";
			}};
			name = Release;
		}};
		{id_tgt_dbg} /* Debug */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
{common_target_settings}
				DEBUG_INFORMATION_FORMAT = dwarf;
				GCC_OPTIMIZATION_LEVEL = 0;
				SWIFT_OPTIMIZATION_LEVEL = "-Onone";
			}};
			name = Debug;
		}};
		{id_tgt_rel} /* Release */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
{common_target_settings}
				DEBUG_INFORMATION_FORMAT = dwarf;
				GCC_OPTIMIZATION_LEVEL = s;
				SWIFT_COMPILATION_MODE = wholemodule;
				SWIFT_OPTIMIZATION_LEVEL = "-O";
			}};
			name = Release;
		}};
/* End XCBuildConfiguration section */

/* Begin XCConfigurationList section */
		{id_proj_cfg_list} /* Build configuration list for PBXProject "Isaac" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{id_proj_dbg} /* Debug */,
				{id_proj_rel} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		}};
		{id_tgt_cfg_list} /* Build configuration list for PBXNativeTarget "Isaac" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{id_tgt_dbg} /* Debug */,
				{id_tgt_rel} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		}};
/* End XCConfigurationList section */
	}};
	rootObject = {id_project} /* Project object */;
}}
"""

    (proj_dir / "project.pbxproj").write_text(pbxproj, encoding="utf-8")

    xcscheme = f"""<?xml version="1.0" encoding="UTF-8"?>
<Scheme
   LastUpgradeVersion = "1640"
   version = "1.7">
   <BuildAction
      parallelizeBuildables = "YES"
      buildImplicitDependencies = "YES">
      <BuildActionEntries>
         <BuildActionEntry
            buildForTesting = "YES"
            buildForRunning = "YES"
            buildForProfiling = "YES"
            buildForArchiving = "YES"
            buildForAnalyzing = "YES">
            <BuildableReference
               BuildableIdentifier = "primary"
               BlueprintIdentifier = "{id_target}"
               BuildableName = "Isaac.app"
               BlueprintName = "Isaac"
               ReferencedContainer = "container:Isaac.xcodeproj">
            </BuildableReference>
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <ArchiveAction
      buildConfiguration = "Release"
      revealArchiveInOrganizer = "YES">
   </ArchiveAction>
</Scheme>
"""
    (schemes_dir / "Isaac.xcscheme").write_text(xcscheme, encoding="utf-8")
    print(f"[gen_xcodeproj] Generated {proj_dir} ({len(sources)} sources, {len(resources)} resources)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
