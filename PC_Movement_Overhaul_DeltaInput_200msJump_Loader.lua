-- PC Movement V3.2.4 / Overhaul profile
-- Pure A/D side movement, immediate side changes, no 16ms sweep or side latch.
-- Delta keypress/keyrelease API; original 200ms jump burst.
local URL="https://raw.githubusercontent.com/hshsagaga1-commits/movimento-de-pc-no-mobile/50bf18ac5b8b0d17f0e0bcb739b70e61da734089/PC_Movement_Overhaul_DeltaInput_200msJump.lua"
local VERSION="3.2.4-overhaul-delta-pure-side-200ms-jump"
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
