local lfs = require "lfs"
local skills = require "ai_skills"

return function()
    local base = "/tmp/luan-ai-skills-test-" .. tostring(os.time())
    lfs.mkdir(base)
    lfs.mkdir(base .. "/.skills")
    lfs.mkdir(base .. "/.skills/legacy")
    local legacy = io.open(base .. "/.skills/legacy/SKILL.md", "w")
    legacy:write("---\nname: legacy-skill\ndescription: Legacy shared skill\n---\n# Legacy shared\n")
    legacy:close()

    lfs.mkdir(base .. "/.shared")
    lfs.mkdir(base .. "/.shared/.skills")
    lfs.mkdir(base .. "/.shared/.skills/shared")
    local shared = io.open(base .. "/.shared/.skills/shared/SKILL.md", "w")
    shared:write("---\nname: shared-skill\ndescription: Shared skill\n---\n# Shared\n")
    shared:close()
    lfs.mkdir(base .. "/.shared/.skills/override")
    local shared_override = io.open(base .. "/.shared/.skills/override/SKILL.md", "w")
    shared_override:write("---\nname: shared-override\ndescription: Shared override skill\n---\n# Shared override\n")
    shared_override:close()
    lfs.mkdir(base .. "/.shared/.skills/multiline")
    local multiline = io.open(base .. "/.shared/.skills/multiline/SKILL.md", "w")
    multiline:write("---\nname: sf-mobile-android-performance\ndescription: >\n  Measure API response times for SF Mobile pages by running the full authentication chain\n  and calling real APIs with timing.\nallowed-tools:\n  - Read\n  - Grep\n---\n# Performance\n")
    multiline:close()
    lfs.mkdir(base .. "/.shared/.skills/multiline/references")
    local reference = io.open(base .. "/.shared/.skills/multiline/references/uiscreen-task.md", "w")
    reference:write("# UIScreen task\n")
    reference:close()

    lfs.mkdir(base .. "/site")
    lfs.mkdir(base .. "/site/.skills")
    lfs.mkdir(base .. "/site/.skills/override")
    local local_override = io.open(base .. "/site/.skills/override/SKILL.md", "w")
    local_override:write("---\nname: local-override\ndescription: Local override skill\n---\n# Local override\n")
    local_override:close()
    lfs.mkdir(base .. "/site/.skills/.skills")
    lfs.mkdir(base .. "/site/.skills/.skills/deep")
    local deep = io.open(base .. "/site/.skills/.skills/deep/SKILL.md", "w")
    deep:write("---\nname: deep-skill\ndescription: Deep skill\n---\n# Deep\n")
    deep:close()
    lfs.mkdir(base .. "/site/.skills/.git")
    lfs.mkdir(base .. "/site/.skills/.hidden")

    local function check(name, condition)
        if not condition then error("FAIL " .. name) end
        print("PASS " .. name)
    end

    check("valid skill name", skills.valid_name("coding.v2"))
    check("reject traversal name", not skills.valid_name("../coding"))
    check("reject slash name", not skills.valid_name("coding/tools"))

    local entries, list_err = skills.list(base, "site")
    check("merge local and shared skills", not list_err and #entries == 5
        and entries[1].path == ".skills/deep"
        and entries[2].path == "legacy"
        and entries[3].path == "multiline"
        and entries[4].path == "override"
        and entries[5].path == "shared")
    check("skill front matter metadata", entries[1].name == "deep-skill"
        and entries[1].description == "Deep skill"
        and entries[2].name == "legacy-skill"
        and entries[3].name == "sf-mobile-android-performance"
        and entries[3].description == "Measure API response times for SF Mobile pages by running the full authentication chain and calling real APIs with timing.")

    local cached_entries = skills.list(base, "site")
    check("skill list cache populated", cached_entries == entries)
    lfs.mkdir(base .. "/site/.skills/explicit-only")
    local explicit_only = io.open(base .. "/site/.skills/explicit-only/SKILL.md", "w")
    explicit_only:write("---\nname: explicit-only\ndescription: Explicit-only skill\n---\n# Explicit only\n")
    explicit_only:close()
    local explicit_content = skills.read(base, "site", "explicit-only")
    check("explicit skill read bypasses metadata cache", explicit_content and explicit_content:find("# Explicit only", 1, true))
    local shared_update = io.open(base .. "/.shared/.skills/shared/SKILL.md", "w")
    shared_update:write("---\nname: shared-skill-v2\ndescription: Updated shared skill\n---\n# Shared v2\n")
    shared_update:close()
    check("ordinary path does not invalidate", skills.invalidate(base, base .. "/site/README.md") == 0)
    check("skill path invalidates cache", skills.invalidate(base, base .. "/.shared/.skills/shared/SKILL.md") > 0)
    local refreshed_entries = skills.list(base, "site")
    local refreshed_shared = false
    for _, entry in ipairs(refreshed_entries) do
        if entry.path == "shared" and entry.name == "shared-skill-v2"
            and entry.description == "Updated shared skill" then
            refreshed_shared = true
        end
    end
    check("invalidated list refreshes metadata", refreshed_entries ~= cached_entries and refreshed_shared)
    check("legacy root migrated", lfs.attributes(base .. "/.skills") == nil)
    check("slug skills are local", lfs.attributes(base .. "/site/.skills", "mode") == "directory"
        and (not lfs.symlinkattributes(base .. "/site/.skills") or lfs.symlinkattributes(base .. "/site/.skills").mode ~= "link"))

    local local_content = skills.read(base, "site", "override")
    check("local skill overrides shared", local_content and local_content:find("# Local override", 1, true))
    local legacy_content = skills.read(base, "site", "legacy")
    check("read migrated shared skill", legacy_content and legacy_content:find("# Legacy shared", 1, true))
    local deep_content = skills.read(base, "site", ".skills/deep")
    check("read nested skills container", deep_content and deep_content:find("# Deep", 1, true))
    local nested_reference = skills.read(base, "site", "multiline", "references/uiscreen-task.md")
    check("read nested skill reference", nested_reference and nested_reference:find("# UIScreen task", 1, true))
    local traversal_content, traversal_err = skills.read(base, "site", "multiline", "../shared/SKILL.md")
    check("reject skill reference traversal", not traversal_content and traversal_err == "invalid skill file path")

    local middle = skills.parse_references("Please use /shared", base, "site")
    check("ignore non-leading reference", #middle == 0)
    local refs = skills.parse_references("/shared Please review", base, "site")
    check("parse merged reference", #refs == 1 and refs[1] == "shared")
    local punctuation_refs = skills.parse_references("/shared，请检查", base, "site")
    check("parse reference before Chinese punctuation", #punctuation_refs == 1 and punctuation_refs[1] == "shared")
    local nested_punctuation_refs = skills.parse_references("/.skills/deep。继续", base, "site")
    check("parse nested reference before punctuation", #nested_punctuation_refs == 1 and nested_punctuation_refs[1] == ".skills/deep")
    local annotated, second = skills.annotate_message("/legacy Please review", base, "site")
    check("annotate migrated reference", annotated == "[AI skill references: legacy]\n/legacy Please review")
    check("annotation returns refs", #second == 1 and second[1] == "legacy")
    local punctuation_annotated = skills.annotate_message("/legacy，请检查", base, "site")
    check("annotate reference before Chinese punctuation", punctuation_annotated == "[AI skill references: legacy]\n/legacy，请检查")

    lfs.rmdir(base .. "/site/.skills/.git")
    lfs.rmdir(base .. "/site/.skills/.hidden")
    os.remove(base .. "/site/.skills/.skills/deep/SKILL.md")
    lfs.rmdir(base .. "/site/.skills/.skills/deep")
    lfs.rmdir(base .. "/site/.skills/.skills")
    os.remove(base .. "/site/.skills/explicit-only/SKILL.md")
    lfs.rmdir(base .. "/site/.skills/explicit-only")
    os.remove(base .. "/site/.skills/override/SKILL.md")
    lfs.rmdir(base .. "/site/.skills/override")
    lfs.rmdir(base .. "/site/.skills")
    os.remove(base .. "/.shared/.skills/shared/SKILL.md")
    lfs.rmdir(base .. "/.shared/.skills/shared")
    os.remove(base .. "/.shared/.skills/override/SKILL.md")
    lfs.rmdir(base .. "/.shared/.skills/override")
    os.remove(base .. "/.shared/.skills/multiline/references/uiscreen-task.md")
    lfs.rmdir(base .. "/.shared/.skills/multiline/references")
    os.remove(base .. "/.shared/.skills/multiline/SKILL.md")
    lfs.rmdir(base .. "/.shared/.skills/multiline")
    os.remove(base .. "/.shared/.skills/legacy/SKILL.md")
    lfs.rmdir(base .. "/.shared/.skills/legacy")
    lfs.rmdir(base .. "/.shared/.skills")
    lfs.rmdir(base .. "/.shared")
    lfs.rmdir(base .. "/site")
    os.remove(base .. "/.skills")
    lfs.rmdir(base)
    return true
end
