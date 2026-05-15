local ssh = require "mcp_client_ssh"

return function()
    local clamp = ssh._clamp_wait_timeout
    assert(type(clamp) == "function", "SSH timeout clamp test hook must be available")
    assert(clamp(nil) == 60, "missing exec timeout should use the 60-second default")
    assert(clamp(nil, ssh._default_transfer_timeout) == 270, "missing transfer timeout should use the 270-second default")
    assert(clamp(0) == 1, "zero timeout should clamp to one second")
    assert(clamp(-10) == 1, "negative timeout should clamp to one second")
    assert(clamp(1.5) == 1.5, "fractional timeout within range should be preserved")
    assert(clamp(270) == 270, "270 seconds should be accepted")
    assert(clamp(300) == 270, "300 seconds should be capped at 270 seconds")
    assert(clamp(999999) == 270, "large timeout should be capped at 270 seconds")
end
