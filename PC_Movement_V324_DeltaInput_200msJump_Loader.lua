-- PC Movement V3.2.4 / Delta keyboard API / original 200ms jump burst
-- Keeps V3.2.4 movement, WASD mapping, and 16ms side transition unchanged.
local URL="https://raw.githubusercontent.com/hshsagaga1-commits/movimento-de-pc-no-mobile/02e553d2688e87d93661f64fc8a7ccb573442d0b/PC_Movement_V324_DeltaInput_200msJump.lua"
local VERSION="3.2.4-recording-no-assist-delta-key-api-200ms-jump"
local env=getgenv()
if env.PCMovementV32 then
    if type(env.PCMovementV32)=="table" and env.PCMovementV32.Version==VERSION then
        return env.PCMovementV32
    end
    warn("[PC Movement] Rejoin before switching builds.")
    return
end
local ok,source=pcall(function() return game:HttpGet(URL,true) end)
if not ok or type(source)~="string" then
    warn("[PC Movement] Download failed: "..tostring(source))
    return
end
local compile,message=loadstring(source)
if not compile then
    warn("[PC Movement] Compile failed: "..tostring(message))
    return
end
local success,result=pcall(compile)
if not success then
    warn("[PC Movement] Startup failed: "..tostring(result))
end
return success and result or nil
