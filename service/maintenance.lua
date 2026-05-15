name = "maintenance"
status = "n/a"

local active = false
local maint_token = nil

function is_active()
    return active
end

function check_token(token)
    return maint_token and token == maint_token
end

function enter(token)
    maint_token = token
    active = true
    print("[maintenance] entered maintenance mode")
end

function leave()
    active = false
    maint_token = nil
    print("[maintenance] left maintenance mode")
end

function get_token()
    return maint_token
end

function onStart()
    status = "ready"
end

function onStop()
    status = "stopped"
end
