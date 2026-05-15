local lfs = require "lfs"
local manifest = require "manifest"

return function()
    local base = "/tmp/luan-manifest-migration-" .. tostring(os.time())
    lfs.mkdir(base)
    lfs.mkdir(base .. "/skills")

    local skill = io.open(base .. "/skills/SKILL.md", "w")
    skill:write("# Legacy site\n\n- [Feature](feature.md) — legacy documentation\n")
    skill:close()
    local detail = io.open(base .. "/skills/feature.md", "w")
    detail:write("# Feature\n")
    detail:close()

    local path = manifest.ensure(base)
    assert(path == base .. "/manifest")
    assert(lfs.attributes(base .. "/manifest", "mode") == "directory")
    assert(lfs.attributes(base .. "/skills") == nil)
    assert(lfs.attributes(base .. "/manifest/MANIFEST.md", "mode") == "file")
    assert(lfs.attributes(base .. "/manifest/feature.md", "mode") == "file")

    os.remove(base .. "/manifest/MANIFEST.md")
    os.remove(base .. "/manifest/feature.md")
    lfs.rmdir(base .. "/manifest")
    lfs.rmdir(base)
    print("PASS legacy skills to manifest migration")
    return true
end
