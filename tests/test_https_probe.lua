-- Probe HTTPS via fan.http.request (v2) to debug outbound SSL
local http = require "fan.http"

return function()
  local urls = {
    "https://httpbin.org/ip",
    "https://api.ai.prod.eu-central-1.aws.ml.hana.ondemand.com/v2/",
  }
  local all_ok = true
  for _, url in ipairs(urls) do
    local resp, err = http.request{url = url, method = "GET", timeout = 15}
    if not resp then
      print(string.format("[%s] FAIL err=%s", url, tostring(err)))
      all_ok = false
    else
      print(string.format("[%s] status=%s error=%s body_len=%d dns=%.3f connect=%.3f tls=%.3f total=%.3f",
        url,
        tostring(resp.status),
        tostring(resp.error),
        resp.body and #resp.body or 0,
        resp.dns_time or 0,
        resp.connect_time or 0,
        resp.appconnect_time or 0,
        resp.total_time or 0))
      if resp.status == 0 then all_ok = false end
    end
  end
  return all_ok
end
