-- Declarative Popup schema/model unit checks.

return function()
    local model = require "ui_runtime_model"
    local popup = {
        type = "popup",
        id = "settings-popup",
        open = true,
        modal = false,
        placement = "right",
        title = "Settings",
        width = 420,
        maxWidth = "90vw",
        height = 300,
        maxHeight = "80vh",
        closeOnBackdrop = false,
        closeOnEscape = true,
        children = {
            { type = "label", id = "popup-label", text = "Body" },
        },
    }

    assert(model.is_component_type("popup") == 1, "popup must be a component type")
    assert(model.is_component_type("not-a-component") == nil, "unknown type must be rejected")

    local snapshot = model.model_from_body(popup)
    local p = snapshot["settings-popup"]
    assert(type(p) == "table", "popup must be present in model snapshot")
    assert(p.open == true and p.modal == false, "popup boolean state must be snapshotted")
    assert(p.placement == "right" and p.title == "Settings", "popup presentation state must be snapshotted")
    assert(p.width == 420 and p.maxWidth == "90vw", "popup width state must be snapshotted")
    assert(p.height == 300 and p.maxHeight == "80vh", "popup height state must be snapshotted")
    assert(p.closeOnBackdrop == false and p.closeOnEscape == true, "popup close policy must be snapshotted")
    assert(snapshot["popup-label"] and snapshot["popup-label"].text == "Body", "popup children must be walked")

    print("PASS declarative popup schema/model")
    return true
end
