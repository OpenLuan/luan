local M = {}

function M.get_site_routes_service()
    local ok, service = pcall(require, "service")
    if not ok then return nil end
    return service.get("site_routes")
end

function M.get_cron_service()
    local ok, service = pcall(require, "service")
    if not ok then return nil end
    return service.get("cron")
end

return M
