-- PC Movement V3.2.4 / Delta keyboard input API
-- Movement logic and jump cadence are preserved from the original V3.2.4 source.
local URL="https://raw.githubusercontent.com/hshsagaga1-commits/movimento-de-pc-no-mobile/2a74112b2a30041a199af9ac8737bf2bd67b8ab0/PC_Movement_V324_DeltaInput.lua"
local VERSION="3.2.4-recording-no-assist-delta-key-api"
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
