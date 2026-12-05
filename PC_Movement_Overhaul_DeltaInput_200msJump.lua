-- PC Movement V3.2.4 / Overhaul profile: pure A-D side input, immediate transitions.
-- V3.1 preserved: 62269b83bb05f3fd5eca76f5eeb7102555afc241
-- V3.1 actual native stack: 3a50d72845066091cec9c7752768a1708d6c40c3
-- V3.1 visual corrections: a48741ca0f7b86f7a2c2631778ee5a86691b180f
local modules={}
modules.lock=function(...)
local shouldContinue = ...
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
-- Synthetic keyboard input is routed through the Delta executor API.

local player = Players.LocalPlayer
local playerGui = player:WaitForChild("PlayerGui")
local LOCK_BIND = "__PCModeLockV5Watch"
local STATUS_GUI = "PCModeLockV5Status"
-- Clean a previous V5 first. The base joystick has its own cleanup too.
local oldLockCleanup = getgenv().__PCModeLockCleanup
if type(oldLockCleanup) == "function" then
    pcall(oldLockCleanup)
end
pcall(function()
    RunService:UnbindFromRenderStep(LOCK_BIND)
end)

-- Keep physical Touch as a SENSOR for our executor bridge, but hide the usual
-- mobile-capability answers from normal Roblox Luau. This does NOT delete Touch
-- from the engine; it prevents the normal Lua control stack from treating it as
-- the preferred control scheme.
local lockEnabled = true
local facadeInstalled = false
local facadeActive = true
local switchLockInstalled = false
local spoofReads = 0
local blockedTouchSwitches = 0
local forcedKeyboardRestores = 0
local keyboardSeedAttempts = 0
local keyboardSeedSucceeded = false
local lastError = "none"

local previousIndex
local previousNamecall
local switchHookTarget
local switchOriginal
local switchOwner
local switchOwnerPrevious, switchOwnerReplacement
local switchHookMode = "none"

local controls
local playerModule
local touchModule
local initialModule
local keyboardModule
local keyboardController

local function cleanText(value, limit)
    local out
    local ok = pcall(function() out = tostring(value) end)
    if not ok then out = "<tostring-error>" end
    out = string.gsub(out or "nil", "[\r\n\t]", " ")
    limit = limit or 120
    if #out > limit then out = string.sub(out, 1, limit) .. "..." end
    return out
end

local function getMeta(tbl)
    local mt
    if type(getrawmetatable) == "function" then
        pcall(function() mt = getrawmetatable(tbl) end)
    end
    if type(mt) ~= "table" then
        pcall(function() mt = getmetatable(tbl) end)
    end
    return type(mt) == "table" and mt or nil
end

local function findMethod(root, name)
    local seen = {}
    local function visit(tbl, depth)
        if type(tbl) ~= "table" or depth > 12 or seen[tbl] then
            return nil
        end
        seen[tbl] = true

        local own
        pcall(function() own = rawget(tbl, name) end)
        if type(own) == "function" then
            return { owner = tbl, fn = own, name = name }
        end

        local index
        pcall(function() index = rawget(tbl, "__index") end)
        local mt = getMeta(tbl)
        local found
        if type(index) == "table" then
            found = visit(index, depth + 1)
            if found then return found end
        end
        if mt then
            found = visit(mt, depth + 1)
            if found then return found end
        end
        return nil
    end
    return visit(root, 0)
end

local function locateControls()
    local scripts = player:FindFirstChild("PlayerScripts")
    local moduleScript = scripts and scripts:FindFirstChild("PlayerModule")
    if not moduleScript then
        return false, "PlayerModule-missing"
    end

    local okModule, module = pcall(require, moduleScript)
    if not okModule or type(module) ~= "table" then
        return false, "PlayerModule-require-failed:" .. cleanText(module)
    end
    playerModule = module

    local okControls, value = pcall(function()
        if type(module.GetControls) == "function" then
            return module:GetControls()
        end
        return rawget(module, "controls")
    end)
    if not okControls or type(value) ~= "table" then
        return false, "controls-unavailable"
    end

    controls = value
    touchModule = rawget(controls, "activeControlModule")
    initialModule = touchModule
    if type(controls.SelectTouchModule) == "function" then
        local ok, selected = pcall(controls.SelectTouchModule, controls)
        if ok and type(selected) == "table" then touchModule = selected end
    end
    return true, "ok"
end

local function callerIsExecutor()
    if type(checkcaller) ~= "function" then
        return false
    end
    local ok, result = pcall(checkcaller)
    return ok and result == true
end

local function installInputFacade()
    if type(hookmetamethod) ~= "function"
        or type(checkcaller) ~= "function"
        or type(getnamecallmethod) ~= "function" then
        return false, "metamethod-hooks-unavailable"
    end

    local closure = type(newcclosure) == "function" and newcclosure or function(fn) return fn end

    local indexReplacement
    indexReplacement = closure(function(self, key)
        if lockEnabled and facadeActive and self == UserInputService and not callerIsExecutor() then
            if key == "PreferredInput" then
                spoofReads += 1
                return Enum.PreferredInput.KeyboardAndMouse
            elseif key == "TouchEnabled" then
                spoofReads += 1
                return false
            elseif key == "KeyboardEnabled" then
                spoofReads += 1
                return true
            elseif key == "MouseEnabled" then
                spoofReads += 1
                return true
            elseif key == "GamepadEnabled" then
                spoofReads += 1
                return false
            end
        end
        return previousIndex(self, key)
    end)

    local okIndex, oldIndex = pcall(function()
        return hookmetamethod(game, "__index", indexReplacement)
    end)
    if not okIndex or type(oldIndex) ~= "function" then
        return false, "__index-hook-failed:" .. cleanText(oldIndex)
    end
    previousIndex = oldIndex

    local namecallReplacement
    namecallReplacement = closure(function(self, ...)
        if lockEnabled and facadeActive and self == UserInputService and not callerIsExecutor() then
            local method = getnamecallmethod()
            if method == "GetLastInputType" then
                spoofReads += 1
                return Enum.UserInputType.Keyboard
            elseif method == "GetPlatform" then
                spoofReads += 1
                local windows
                pcall(function() windows = Enum.Platform.Windows end)
                if windows then return windows end
            end
        end
        return previousNamecall(self, ...)
    end)

    local okNamecall, oldNamecall = pcall(function()
        return hookmetamethod(game, "__namecall", namecallReplacement)
    end)
    if not okNamecall or type(oldNamecall) ~= "function" then
        -- Restore __index if the second half cannot be installed.
        pcall(function() hookmetamethod(game, "__index", previousIndex) end)
        previousIndex = nil
        return false, "__namecall-hook-failed:" .. cleanText(oldNamecall)
    end
    previousNamecall = oldNamecall
    facadeInstalled = true
    return true, "installed"
end

local facadeRestored = false
local function restoreInputFacade()
    if not facadeInstalled or facadeRestored then return end
    -- Restore at the bootstrap boundary. Stop must not overwrite a later hook.
    facadeRestored = true
    if previousNamecall then pcall(hookmetamethod, game, "__namecall", previousNamecall) end
    if previousIndex then pcall(hookmetamethod, game, "__index", previousIndex) end
end

local function getUpvalues(fn)
    local getter = (debug and debug.getupvalues) or getupvalues
    if type(getter) ~= "function" then
        return nil
    end
    local ok, values = pcall(getter, fn)
    if ok and type(values) == "table" then
        return values
    end
    return nil
end

local function discoverKeyboardFromUpvalues()
    if type(controls) ~= "table" then return nil end
    local target = findMethod(controls, "SelectComputerMovementModule")
    if not target then return nil end

    local values = getUpvalues(target.fn)
    if not values then return nil end
    for _, value in pairs(values) do
        if type(value) == "table" then
            local candidate
            local ok = pcall(function()
                candidate = value[Enum.UserInputType.Keyboard]
            end)
            if ok and type(candidate) == "table" then
                return candidate
            end
        end
    end
    return nil
end

local function seedCancelled()
    if shouldContinue() then return false end
    local selected = rawget(controls, "activeControlModule")
    if type(selected) == "table" and selected ~= initialModule and selected ~= touchModule then
        keyboardModule = selected -- cleanup can restore the controller selected before the seed
    end
    return true
end

local function seedKeyboardInput()
    keyboardSeedAttempts += 1
    local ok = pcall(function()
        -- Non-movement key: only makes Roblox run its keyboard-input selection path.
        keypress(Enum.KeyCode.LeftControl)
        task.wait(0.035)
        keyrelease(Enum.KeyCode.LeftControl)
    end)
    if not ok then
        return false
    end

    if seedCancelled() then return false end
    for _ = 1, 10 do
        task.wait(0.025)
        if seedCancelled() then return false end
        local activeModule = rawget(controls, "activeControlModule")
        if type(activeModule) == "table" and activeModule ~= touchModule then
            keyboardModule = activeModule
            keyboardController = rawget(controls, "activeController")
            keyboardSeedSucceeded = true
            return true
        end
    end
    return false
end

local function discoverKeyboardModule()
    keyboardModule = discoverKeyboardFromUpvalues()
    if keyboardModule then
        if touchModule == keyboardModule then touchModule = nil end
        return true, "upvalue-map"
    end

    if seedKeyboardInput() then
        return true, "synthetic-keyboard-selection"
    end
    if not shouldContinue() then return false, "cancelled" end

    -- With the facade active, this asks ControlModule to resolve computer input
    -- while it sees KeyboardEnabled=true.
    local target = findMethod(controls, "OnComputerMovementModeChange")
    if target then
        pcall(function() target.fn(controls) end)
        task.wait(0.03)
        local activeModule = rawget(controls, "activeControlModule")
        if type(activeModule) == "table" and activeModule ~= touchModule then
            keyboardModule = activeModule
            keyboardController = rawget(controls, "activeController")
            return true, "computer-mode-change"
        end
    end

    return false, "keyboard-module-not-found"
end

local function installSwitchLock()
    if type(controls) ~= "table" or type(keyboardModule) ~= "table" then
        return false, "missing-controls-or-keyboard-module"
    end

    local target = findMethod(controls, "SwitchToController")
    if not target then
        return false, "SwitchToController-missing"
    end

    switchHookTarget = target.fn
    local replacement

    if type(hookfunction) == "function" then
        local original
        replacement = function(self, module, ...)
            if lockEnabled and self == controls and touchModule ~= nil and module == touchModule then
                blockedTouchSwitches += 1
                if rawget(self, "activeControlModule") ~= keyboardModule then
                    forcedKeyboardRestores += 1
                    return original(self, keyboardModule, ...)
                end
                return nil
            end
            return original(self, module, ...)
        end

        local ok, old = pcall(function()
            return hookfunction(target.fn, replacement)
        end)
        if ok and type(old) == "function" then
            original = old
            switchOriginal = old
            switchHookMode = "hookfunction"
            switchLockInstalled = true
            return true, "hookfunction"
        end
    end

    -- Fallback for executors without hookfunction: replace the method on the
    -- table where it was actually found. Existing dynamic self:method() calls
    -- will still pass through this gate.
    switchOwner = target.owner
    switchOwnerPrevious = rawget(switchOwner, target.name)
    if type(switchOwnerPrevious) ~= "function" then
        return false, "raw-method-replacement-unavailable"
    end
    switchOriginal = switchOwnerPrevious
    replacement = function(self, module, ...)
        if lockEnabled and self == controls and touchModule ~= nil and module == touchModule then
            blockedTouchSwitches += 1
            if rawget(self, "activeControlModule") ~= keyboardModule then
                forcedKeyboardRestores += 1
                return switchOriginal(self, keyboardModule, ...)
            end
            return nil
        end
        return switchOriginal(self, module, ...)
    end
    rawset(switchOwner, target.name, replacement)
    switchOwnerReplacement = replacement
    switchHookMode = "rawset"
    switchLockInstalled = true
    return true, "rawset"
end

local function forceKeyboardNow()
    if type(controls) ~= "table" or type(keyboardModule) ~= "table" then
        return false
    end

    local current = rawget(controls, "activeControlModule")
    if current == keyboardModule then
        keyboardController = rawget(controls, "activeController")
        return true
    end

    local target = findMethod(controls, "SwitchToController")
    local fn = switchOriginal or (target and target.fn)
    if type(fn) ~= "function" then
        return false
    end

    local ok = pcall(function()
        fn(controls, keyboardModule)
    end)
    if ok then
        keyboardController = rawget(controls, "activeController")
        forcedKeyboardRestores += 1
    end
    return ok
end

local function keepTouchGuiVisible()
    local touchGui = playerGui:FindFirstChild("TouchGui")
    if touchGui and touchGui:IsA("ScreenGui") and not touchGui.Enabled then
        touchGui.Enabled = true
    end
end

local statusGui
getgenv().__PCModeLockCleanup = function()
    lockEnabled = false

    pcall(function()
        RunService:UnbindFromRenderStep(LOCK_BIND)
    end)

    if switchLockInstalled then
        if switchHookMode == "hookfunction" and type(hookfunction) == "function"
            and type(switchHookTarget) == "function" and type(switchOriginal) == "function" then
            pcall(function()
                hookfunction(switchHookTarget, switchOriginal)
            end)
        elseif switchHookMode == "rawset" and type(switchOwner) == "table"
            and type(switchOwnerPrevious) == "function" and rawget(switchOwner, "SwitchToController") == switchOwnerReplacement then
            pcall(function()
                rawset(switchOwner, "SwitchToController", switchOwnerPrevious)
            end)
        end
    end

    restoreInputFacade()

    if type(controls) == "table" and keyboardModule and initialModule ~= keyboardModule
        and rawget(controls, "activeControlModule") == keyboardModule then
        local switch = switchOriginal or switchOwnerPrevious or controls.SwitchToController
        if type(switch) == "function" then pcall(switch, controls, initialModule) end
    end

    if statusGui then
        pcall(function() statusGui:Destroy() end)
    end

    getgenv().PCModeLock = nil
    getgenv().__PCModeLockCleanup = nil
end

local controlsOk, controlsStatus = locateControls()
if not shouldContinue() then return end
if not controlsOk then
    lastError = controlsStatus
else
    local facadeOk, facadeStatus = installInputFacade()
    if not facadeOk then
        lastError = facadeStatus
    end

    local keyboardOk, keyboardStatus = discoverKeyboardModule()
    if not shouldContinue() then return end
    if not keyboardOk then
        lastError = keyboardStatus
    else
        -- Switch once before installing the gate, then reject future Touch module
        -- selections even when the physical screen keeps producing Touch events.
        if not forceKeyboardNow() then
            lastError = "initial-keyboard-force-failed"
        end
        local switchOk, switchStatus = installSwitchLock()
        if not switchOk then
            lastError = switchStatus
        end
    end
end

facadeActive = false
restoreInputFacade()
local oldStatus = playerGui:FindFirstChild(STATUS_GUI)
if oldStatus then oldStatus:Destroy() end
statusGui = Instance.new("ScreenGui")
statusGui.Name = STATUS_GUI
statusGui.ResetOnSpawn = false
statusGui.IgnoreGuiInset = true
statusGui.DisplayOrder = 10001
statusGui.Parent = playerGui

local statusLabel = Instance.new("TextLabel")
statusLabel.Name = "Status"
statusLabel.BackgroundTransparency = 0.35
statusLabel.BackgroundColor3 = Color3.new(0, 0, 0)
statusLabel.TextColor3 = Color3.new(1, 1, 1)
statusLabel.BorderSizePixel = 0
statusLabel.Position = UDim2.fromOffset(8, 7)
statusLabel.Size = UDim2.fromOffset(370, 24)
statusLabel.Font = Enum.Font.Code
statusLabel.TextSize = 12
statusLabel.TextXAlignment = Enum.TextXAlignment.Left
statusLabel.Text = " PC LOCK starting..."
statusLabel.Parent = statusGui

local displayedController, displayedSwitches
RunService:BindToRenderStep(LOCK_BIND, Enum.RenderPriority.Last.Value - 1, function()
    if not lockEnabled then return end

    keepTouchGuiVisible()

    if type(controls) == "table" and type(keyboardModule) == "table" then
        local activeModule = rawget(controls, "activeControlModule")
        -- Only correct a real regression back into the captured Touch module.
        -- nil (menus/textboxes) and unrelated modules are left alone.
        if touchModule ~= nil and activeModule == touchModule then
            forceKeyboardNow()
        end
    end

    if not statusGui.Enabled then return end
    local controllerState = "NOCTRL"
    if type(controls) == "table" then
        local active = rawget(controls, "activeControlModule")
        if keyboardModule and active == keyboardModule then
            controllerState = "PC"
        elseif touchModule and active == touchModule then
            controllerState = "TOUCH"
        elseif active == nil then
            controllerState = "NONE"
        else
            controllerState = "OTHER"
        end
    end

    if controllerState == displayedController and blockedTouchSwitches == displayedSwitches then return end
    displayedController, displayedSwitches = controllerState, blockedTouchSwitches
    statusLabel.Text = string.format(
        " PC LOCK:%s  CTRL:%s  touch-switch blocked:%d  facade:%s",
        switchLockInstalled and "ON" or "PARTIAL",
        controllerState,
        blockedTouchSwitches,
        facadeInstalled and "PASS" or "OFF"
    )
end)

getgenv().PCModeLock = {
    Version = "3.2-preserved-pc-lock",
    SetEnabled = function(value)
        lockEnabled = value ~= false
        statusGui.Enabled = lockEnabled
        if lockEnabled then
            forceKeyboardNow()
        end
        return lockEnabled
    end,
    IsEnabled = function()
        return lockEnabled
    end,
    GetState = function()
        return {
            facadeInstalled = facadeInstalled,
            switchLockInstalled = switchLockInstalled,
            switchHookMode = switchHookMode,
            touchModuleFound = type(touchModule) == "table",
            keyboardModuleFound = type(keyboardModule) == "table",
            keyboardSeedAttempts = keyboardSeedAttempts,
            keyboardSeedSucceeded = keyboardSeedSucceeded,
            blockedTouchSwitches = blockedTouchSwitches,
            forcedKeyboardRestores = forcedKeyboardRestores,
            spoofReads = spoofReads,
            lastError = lastError,
        }
    end,
}
end
modules.camera=function(...)
local Players=game:GetService("Players")
local RunService=game:GetService("RunService")
local UserInputService=game:GetService("UserInputService")

local player=Players.LocalPlayer
local playerGui=player:WaitForChild("PlayerGui")
local BIND_NAME="__PCCameraTouchRightHalfGateV5"
-- Camera-only touch separation: once a finger starts on the movement joystick,
-- keep that entire finger excluded from camera input until it lifts.
local DEADZONE_RADIUS_SCALE=1.0

local oldCleanup=getgenv().__PCCameraTouchRightHalfGateV5Cleanup
if type(oldCleanup)=="function" then pcall(oldCleanup) end
pcall(function() RunService:UnbindFromRenderStep(BIND_NAME) end)

local playerModule=nil
local cameras=nil
local activeController=nil
local installedHooks={}
local hookEpoch=0
local blockedTouches=setmetatable({}, {__mode="k"})
local blockedTouchIds={}
local inputConnections={}
local leftBeginsBlocked=0
local leftChangesBlocked=0
local leftEndsBlocked=0
local rightBeginsPassed=0
local rightChangesPassed=0
local rightEndsPassed=0
local installErrors=0
local reinstallCount=0

local function isTouch(input)
    local t=nil
    pcall(function() t=input.UserInputType end)
    return t==Enum.UserInputType.Touch
end

local function touchPosition(input)
    local position=nil
    pcall(function() position=input.Position end)
    if typeof(position)=="Vector3" then
        return Vector2.new(position.X,position.Y)
    elseif typeof(position)=="Vector2" then
        return position
    end
    return nil
end

local function inJoystickDeadzone(input)
    local position=touchPosition(input)
    if not position then return false end

    -- Match the exact custom joystick by its current rendered rectangle.
    -- This avoids hit-test inconsistencies caused by the native-look image overlay,
    -- while not blocking the rest of the left half of the screen.
    local overlay=playerGui:FindFirstChild("PCKeyboardTouchBridgeV52Overlay")
    local joystick=overlay and overlay:FindFirstChild("PCJoystick",true)
    if not joystick or not joystick:IsA("GuiObject") then return false end

    local p=joystick.AbsolutePosition
    local s=joystick.AbsoluteSize
    return position.X>=p.X and position.X<=p.X+s.X
        and position.Y>=p.Y and position.Y<=p.Y+s.Y
end

local function getTouchId(input)
    local id=nil
    pcall(function() id=input.TouchId end)
    if type(id)=="number" then return id end
    return nil
end

local function bridgeOwnsTouch(input)
    local bridge=getgenv().PCKeyboardTouchBridgeV52
    return type(bridge)=="table" and type(bridge.OwnsTouch)=="function" and bridge.OwnsTouch(input)
end

local function isBlockedTouch(input)
    local id=getTouchId(input)
    return blockedTouches[input]==true
        or (id~=nil and blockedTouchIds[id]==true)
        or bridgeOwnsTouch(input)
end

-- Track touches at the global input layer, even when the joystick GUI captures
-- Began before BaseCamera sees it. Keep each touch blocked until that finger lifts.
inputConnections[#inputConnections+1]=UserInputService.InputBegan:Connect(function(input)
    if not isTouch(input) then return end

    -- Block only a touch that starts on the movement joystick.
    -- Do not suppress camera touches based on a global finger count: a stale
    -- count can make later touches appear ignored until a gesture settles.
    if inJoystickDeadzone(input) then
        blockedTouches[input]=true
        local id=getTouchId(input)
        if id~=nil then blockedTouchIds[id]=true end
    end
end)
inputConnections[#inputConnections+1]=UserInputService.InputEnded:Connect(function(input)
    if isTouch(input) then
        blockedTouches[input]=nil
        local id=getTouchId(input)
        if id~=nil then blockedTouchIds[id]=nil end
    end
end)

inputConnections[#inputConnections+1]=UserInputService.WindowFocusReleased:Connect(function()
    table.clear(blockedTouches)
    table.clear(blockedTouchIds)
end)

local function getMeta(tbl)
    local mt=nil
    if type(getrawmetatable)=="function" then pcall(function() mt=getrawmetatable(tbl) end) end
    if type(mt)~="table" then pcall(function() mt=getmetatable(tbl) end) end
    return type(mt)=="table" and mt or nil
end

local function findMethod(root,name)
    local seen={}
    local function visit(tbl,depth)
        if type(tbl)~="table" or depth>14 or seen[tbl] then return nil end
        seen[tbl]=true
        local own=nil
        pcall(function() own=rawget(tbl,name) end)
        if type(own)=="function" then
            return {fn=own,owner=tbl,name=name}
        end
        local index=nil
        pcall(function() index=rawget(tbl,"__index") end)
        local found=nil
        if type(index)=="table" then
            found=visit(index,depth+1)
            if found then return found end
        end
        local mt=getMeta(tbl)
        if mt then
            found=visit(mt,depth+1)
            if found then return found end
        end
        return nil
    end
    return visit(root,0)
end

local function getCameras()
    if type(cameras)=="table" then return cameras end
    local scripts=player:FindFirstChild("PlayerScripts")
    local moduleScript=scripts and scripts:FindFirstChild("PlayerModule")
    if not moduleScript then return nil end
    if type(playerModule)~="table" then
        pcall(function() playerModule=require(moduleScript) end)
    end
    if type(playerModule)~="table" then return nil end
    pcall(function()
        if type(playerModule.GetCameras)=="function" then cameras=playerModule:GetCameras() end
        if type(cameras)~="table" then cameras=rawget(playerModule,"cameras") end
    end)
    return cameras
end

local function getActiveController()
    local module=getCameras()
    if type(module)~="table" then return nil end
    local controller=rawget(module,"activeCameraController")
    if type(controller)~="table" and type(module.GetActiveCameraController)=="function" then
        pcall(function() controller=module:GetActiveCameraController() end)
    end
    return type(controller)=="table" and controller or nil
end

local function restoreHooks()
    hookEpoch+=1
    for i=#installedHooks,1,-1 do
        local h=installedHooks[i]
        if h.mode=="hookfunction" and type(hookfunction)=="function" then
            pcall(function() hookfunction(h.target,h.original) end)
        elseif h.mode=="rawset" and type(h.owner)=="table" and type(h.original)=="function" then
            if rawget(h.owner,h.name)==h.replacement then pcall(rawset,h.owner,h.name,h.original) end
        end
    end
    table.clear(installedHooks)
end

local function installOne(target,replacementFactory)
    if not target or type(target.fn)~="function" then return false end

    if type(hookfunction)=="function" then
        local original=nil
        local replacement=replacementFactory(function(...)
            return original(...)
        end)
        local ok,old=pcall(function() return hookfunction(target.fn,replacement) end)
        if ok and type(old)=="function" then
            original=old
            installedHooks[#installedHooks+1]={mode="hookfunction",target=target.fn,original=old}
            return true
        end
    end

    local previous=nil
    pcall(function() previous=rawget(target.owner,target.name) end)
    if type(previous)=="function" then
        local replacement=replacementFactory(previous)
        local ok=pcall(function() rawset(target.owner,target.name,replacement) end)
        if ok then
            installedHooks[#installedHooks+1]={mode="rawset",owner=target.owner,name=target.name,original=previous,replacement=replacement}
            return true
        end
    end

    installErrors+=1
    return false
end

local function installForController(controller)
    restoreHooks()
    blockedTouches=setmetatable({}, {__mode="k"})
    if type(controller)~="table" then return false end

    local epoch=hookEpoch
    local began=findMethod(controller,"OnInputBegan")
    local changed=findMethod(controller,"OnInputChanged")
    local ended=findMethod(controller,"OnInputEnded")

    local beganOk=installOne(began,function(callOriginal)
        return function(self,input,...)
            if epoch==hookEpoch and self==getActiveController() and isTouch(input) then
                if isBlockedTouch(input) or inJoystickDeadzone(input) then
                    blockedTouches[input]=true
                    local id=getTouchId(input)
                    if id~=nil then blockedTouchIds[id]=true end
                    leftBeginsBlocked+=1
                    return nil
                else
                    blockedTouches[input]=nil
                    rightBeginsPassed+=1
                end
            end
            return callOriginal(self,input,...)
        end
    end)

    local changedOk=installOne(changed,function(callOriginal)
        return function(self,input,...)
            if epoch==hookEpoch and self==getActiveController() and isTouch(input) then
                if isBlockedTouch(input) then
                    blockedTouches[input]=true
                    local id=getTouchId(input)
                    if id~=nil then blockedTouchIds[id]=true end
                    leftChangesBlocked+=1
                    return nil
                end

                -- Every non-joystick touch follows Roblox's original camera path across
                -- the ENTIRE screen. Never classify by left/right side or current position.
                rightChangesPassed+=1
            end
            return callOriginal(self,input,...)
        end
    end)

    local endedOk=installOne(ended,function(callOriginal)
        return function(self,input,...)
            if epoch==hookEpoch and self==getActiveController() and isTouch(input) then
                if isBlockedTouch(input) then
                    blockedTouches[input]=nil
                    local id=getTouchId(input)
                    if id~=nil then blockedTouchIds[id]=nil end
                    leftEndsBlocked+=1
                    return nil
                end
            end
            return callOriginal(self,input,...)
        end
    end)

    reinstallCount+=1
    return beganOk and changedOk and endedOk
end

activeController=getActiveController()
if activeController then
    pcall(function() installForController(activeController) end)
end

RunService:BindToRenderStep(BIND_NAME,Enum.RenderPriority.Camera.Value-6,function()
    local controller=getActiveController()
    if controller~=activeController then
        activeController=controller
        pcall(function() installForController(activeController) end)
    end
end)

getgenv().PCCameraTouchRightHalfGateV5={
    Version="6.1-fullscreen-normal-camera-except-joystick",
    DeadzoneRadiusScale=DEADZONE_RADIUS_SCALE,
    GetState=function()
        return {
            installedHooks=#installedHooks,
            reinstallCount=reinstallCount,
            installErrors=installErrors,
            leftBeginsBlocked=leftBeginsBlocked,
            leftChangesBlocked=leftChangesBlocked,
            leftEndsBlocked=leftEndsBlocked,
            rightBeginsPassed=rightBeginsPassed,
            rightChangesPassed=rightChangesPassed,
            rightEndsPassed=rightEndsPassed,
        }
    end,
}

getgenv().__PCCameraTouchRightHalfGateV5Cleanup=function()
    pcall(function() RunService:UnbindFromRenderStep(BIND_NAME) end)
    for _,connection in ipairs(inputConnections) do pcall(function() connection:Disconnect() end) end
    table.clear(inputConnections)
    table.clear(blockedTouchIds)
    restoreHooks()
    blockedTouches=setmetatable({}, {__mode="k"})
    getgenv().PCCameraTouchRightHalfGateV5=nil
    getgenv().__PCCameraTouchRightHalfGateV5Cleanup=nil
end
end
modules.wake=function(...)
local Players=game:GetService("Players")
local RunService=game:GetService("RunService")

local player=Players.LocalPlayer
local playerGui=player:WaitForChild("PlayerGui")

local BIND_NAME="__PCKeyboardControllerWakeV5"
local GUI_NAME="PCKeyboardControllerWakeV5Status"

local oldCleanup=getgenv().__PCKeyboardControllerWakeV5Cleanup
if type(oldCleanup)=="function" then pcall(oldCleanup) end
pcall(function() RunService:UnbindFromRenderStep(BIND_NAME) end)
local oldGui=playerGui:FindFirstChild(GUI_NAME)
if oldGui then oldGui:Destroy() end

local playerModule=nil
local controls=nil
local wakeAttempts=0
local updateCalls=0
local directEnableCalls=0
local wakeErrors=0
local lastStatus="starting"

pcall(function()
    local scripts=player:FindFirstChild("PlayerScripts")
    local moduleScript=scripts and scripts:FindFirstChild("PlayerModule")
    if moduleScript then playerModule=require(moduleScript) end
    if type(playerModule)=="table" then
        if type(playerModule.GetControls)=="function" then controls=playerModule:GetControls() end
        if type(controls)~="table" then controls=rawget(playerModule,"controls") end
    end
end)

local gui=Instance.new("ScreenGui")
gui.Name=GUI_NAME
gui.ResetOnSpawn=false
gui.IgnoreGuiInset=true
gui.DisplayOrder=10040
gui.Parent=playerGui

local label=Instance.new("TextLabel")
label.Name="WakeStatus"
label.BackgroundColor3=Color3.new(0,0,0)
label.BackgroundTransparency=0.28
label.TextColor3=Color3.new(1,1,1)
label.BorderSizePixel=0
label.Position=UDim2.fromOffset(8,34)
label.Size=UDim2.fromOffset(620,24)
label.Font=Enum.Font.Code
label.TextSize=12
label.TextXAlignment=Enum.TextXAlignment.Left
label.Text=" PC CTRL WAKE starting..."
label.Parent=gui

local function readEnabled(controller)
    if type(controller)~="table" then return nil end
    local value=nil
    pcall(function()
        value=rawget(controller,"enabled")
        if value==nil then value=rawget(controller,"Enabled") end
    end)
    return value
end

local lastAttemptController
local nextWakeAt=-math.huge
local function ensureEnabled()
    if type(controls)~="table" then
        lastStatus="controls-missing"
        return
    end

    local activeController=rawget(controls,"activeController")
    local activeModule=rawget(controls,"activeControlModule")
    local controlsEnabled=rawget(controls,"controlsEnabled")
    if type(activeController)~="table" or type(activeModule)~="table" then
        lastStatus="active-pc-controller-missing"
        return
    end

    local before=readEnabled(activeController)
    if before==true then
        nextWakeAt=-math.huge
        lastStatus="already-enabled"
        return
    end

    if controlsEnabled==false then
        nextWakeAt=-math.huge
        lastStatus="global-controls-disabled"
        return
    end
    local now=os.clock()
    if activeController==lastAttemptController and now<nextWakeAt then return end
    lastAttemptController,nextWakeAt=activeController,now+0.125
    wakeAttempts+=1

    -- First use Roblox's own ControlModule activation path. This is the least
    -- invasive correction and mirrors what SwitchToController is supposed to do.
    if controlsEnabled~=false and type(controls.UpdateActiveControlModuleEnabled)=="function" then
        local ok=pcall(function()
            controls:UpdateActiveControlModuleEnabled()
        end)
        if ok then updateCalls+=1 else wakeErrors+=1 end
    end

    local afterUpdate=readEnabled(activeController)
    if afterUpdate==true then
        lastStatus="enabled-by-controlmodule"
        return
    end

    -- If the selected keyboard controller is still asleep even though global
    -- controls are not disabled, wake that exact active controller. We do not
    -- touch Player:Move, Humanoid CFrame, WalkSpeed, camera, or Touch routing.
    if controlsEnabled~=false and type(activeController.Enable)=="function" then
        local ok=pcall(function()
            activeController:Enable(true)
        end)
        if ok then directEnableCalls+=1 else wakeErrors+=1 end
    end

    local final=readEnabled(activeController)
    if final==true then
        lastStatus="enabled-directly"
    elseif controlsEnabled==false then
        lastStatus="global-controls-disabled"
    else
        lastStatus="enable-failed"
    end
end

local displayedStatus,displayedEnabled,displayedGlobal,displayedAttempts
RunService:BindToRenderStep(BIND_NAME,Enum.RenderPriority.Input.Value-1,function()
    ensureEnabled()
    if not gui.Enabled then return end

    local controller=nil
    local global=nil
    local enabled=nil
    if type(controls)=="table" then
        controller=rawget(controls,"activeController")
        global=rawget(controls,"controlsEnabled")
        enabled=readEnabled(controller)
    end

    if displayedStatus==lastStatus and displayedEnabled==enabled and displayedGlobal==global
        and displayedAttempts==wakeAttempts then return end
    displayedStatus,displayedEnabled,displayedGlobal,displayedAttempts=lastStatus,enabled,global,wakeAttempts
    label.Text=string.format(
        " PC CTRL WAKE:%s  ctrlEn:%s global:%s attempts:%d CM:%d direct:%d err:%d",
        lastStatus,tostring(enabled),tostring(global),wakeAttempts,updateCalls,directEnableCalls,wakeErrors
    )
end)

getgenv().PCKeyboardControllerWakeV5={
    Version="5.5-enable-selected-keyboard-controller",
    GetState=function()
        local controller=type(controls)=="table" and rawget(controls,"activeController") or nil
        return {
            status=lastStatus,
            controllerEnabled=readEnabled(controller),
            controlsEnabled=type(controls)=="table" and rawget(controls,"controlsEnabled") or nil,
            wakeAttempts=wakeAttempts,
            updateCalls=updateCalls,
            directEnableCalls=directEnableCalls,
            errors=wakeErrors,
        }
    end,
}

getgenv().__PCKeyboardControllerWakeV5Cleanup=function()
    pcall(function() RunService:UnbindFromRenderStep(BIND_NAME) end)
    pcall(function() gui:Destroy() end)
    getgenv().PCKeyboardControllerWakeV5=nil
    getgenv().__PCKeyboardControllerWakeV5Cleanup=nil
end
end
modules.visual=function(...)
local Players=game:GetService("Players")
local Workspace=game:GetService("Workspace")
local UserInputService=game:GetService("UserInputService")

local player=Players.LocalPlayer
local playerGui=player:WaitForChild("PlayerGui")

-- Exact assets/crops used by Roblox's own fixed TouchThumbstick + TouchJump.
local THUMBSTICK_SHEET="rbxasset://textures/ui/TouchControlsSheet.png"
local JUMP_SHEET="rbxasset://textures/ui/Input/TouchControlsSheetV2.png"

local oldCleanup=getgenv().__PCRobloxNativeVisualV5Cleanup
if type(oldCleanup)=="function" then pcall(oldCleanup) end

local overlay=playerGui:FindFirstChild("PCKeyboardTouchBridgeV52Overlay")
if not overlay then
    overlay=playerGui:WaitForChild("PCKeyboardTouchBridgeV52Overlay",3)
end
if not overlay then error("PCKeyboardTouchBridgeV52Overlay missing") end

local joystick=overlay:FindFirstChild("PCJoystick",true)
local knob=joystick and joystick:FindFirstChild("Knob")
local jumpButton=overlay:FindFirstChild("PCJump",true)
if not joystick or not knob or not jumpButton then
    error("native visual targets missing")
end

-- Remember original properties once so cleanup is exact even after resize events.
local original=setmetatable({}, {__mode="k"})
local function setProp(instance,property,value)
    if not instance then return end
    local perInstance=original[instance]
    if not perInstance then
        perInstance={}
        original[instance]=perInstance
    end
    if perInstance[property]==nil then
        local ok,current=pcall(function() return instance[property] end)
        if ok then perInstance[property]={present=true,value=current} end
    end
    pcall(function() instance[property]=value end)
end

local created={}
local connections={}
local hiddenGuiStates=setmetatable({}, {__mode="k"})

local cameraViewportConnection
getgenv().__PCRobloxNativeVisualV5Cleanup=function()
    if cameraViewportConnection then
        pcall(function() cameraViewportConnection:Disconnect() end)
        cameraViewportConnection=nil
    end
    for _,connection in ipairs(connections) do
        pcall(function() connection:Disconnect() end)
    end
    table.clear(connections)

    for _,instance in ipairs(created) do
        pcall(function() instance:Destroy() end)
    end
    table.clear(created)

    for instance,properties in pairs(original) do
        if instance and instance.Parent then
            for property,snapshot in pairs(properties) do
                if snapshot.present then
                    pcall(function() instance[property]=snapshot.value end)
                end
            end
        end
    end

    for gui,wasEnabled in pairs(hiddenGuiStates) do
        if gui and gui.Parent then
            pcall(function() gui.Enabled=wasEnabled end)
        end
    end

    getgenv().PCRobloxNativeVisualV5=nil
    getgenv().__PCRobloxNativeVisualV5Cleanup=nil
end

local function hideDebugGui(name)
    local gui=playerGui:FindFirstChild(name)
    if gui and gui:IsA("ScreenGui") then
        hiddenGuiStates[gui]=gui.Enabled
        gui.Enabled=false
    end
end

for _,name in ipairs({
    "PCModeLockV5Status",
    "PCKeyboardControllerWakeV5Status",
    "PCInputRouteProbeV54",
}) do
    hideDebugGui(name)
end

-- Remove the temporary custom look without touching its input connections.
setProp(joystick,"AnchorPoint",Vector2.new(0,0))
setProp(joystick,"BackgroundTransparency",1)
setProp(joystick,"Text","")
local joystickStroke=joystick:FindFirstChildOfClass("UIStroke")
if joystickStroke then setProp(joystickStroke,"Transparency",1) end

setProp(knob,"AnchorPoint",Vector2.new(0.5,0.5))
setProp(knob,"BackgroundTransparency",1)
local knobStroke=knob:FindFirstChildOfClass("UIStroke")
if knobStroke then setProp(knobStroke,"Transparency",1) end

setProp(jumpButton,"AnchorPoint",Vector2.new(0,0))
setProp(jumpButton,"BackgroundTransparency",1)
setProp(jumpButton,"Text","")
local jumpStroke=jumpButton:FindFirstChildOfClass("UIStroke")
if jumpStroke then setProp(jumpStroke,"Transparency",1) end

-- Roblox fixed thumbstick outer ring: TouchControlsSheet.png [0,0,220,220].
local outerImage=Instance.new("ImageLabel")
outerImage.Name="RobloxThumbstickOuter"
outerImage.BackgroundTransparency=1
outerImage.Image=THUMBSTICK_SHEET
outerImage.ImageRectOffset=Vector2.new(0,0)
outerImage.ImageRectSize=Vector2.new(220,220)
outerImage.ImageTransparency=0
outerImage.Position=UDim2.fromOffset(0,0)
outerImage.ZIndex=joystick.ZIndex
outerImage.Active=false
outerImage.Parent=joystick
created[#created+1]=outerImage

-- Roblox fixed thumbstick inner stick: same sheet [220,0,111,111].
local stickImage=Instance.new("ImageLabel")
stickImage.Name="RobloxThumbstickStick"
stickImage.BackgroundTransparency=1
stickImage.Image=THUMBSTICK_SHEET
stickImage.ImageRectOffset=Vector2.new(220,0)
stickImage.ImageRectSize=Vector2.new(111,111)
stickImage.ImageTransparency=0
stickImage.Size=UDim2.fromScale(1,1)
stickImage.Position=UDim2.fromScale(0,0)
stickImage.ZIndex=knob.ZIndex
stickImage.Active=false
stickImage.Parent=knob
created[#created+1]=stickImage

-- Roblox jump button: TouchControlsSheetV2.png regular [1,146,144,144].
local jumpImage=Instance.new("ImageLabel")
jumpImage.Name="RobloxJumpButton"
jumpImage.BackgroundTransparency=1
jumpImage.Image=JUMP_SHEET
jumpImage.ImageRectOffset=Vector2.new(1,146)
jumpImage.ImageRectSize=Vector2.new(144,144)
jumpImage.ImageTransparency=0
jumpImage.Size=UDim2.fromScale(1,1)
jumpImage.Position=UDim2.fromOffset(0,0)
jumpImage.ZIndex=jumpButton.ZIndex
jumpImage.Active=false
jumpImage.Parent=jumpButton
created[#created+1]=jumpImage

local function viewportSize()
    local camera=Workspace.CurrentCamera
    return camera and camera.ViewportSize or Vector2.new(896,414)
end

local function applyNativeLayout()
    local viewport=viewportSize()
    local minAxis=math.min(viewport.X,viewport.Y)
    local isSmallScreen=minAxis<=500

    -- Exact TouchThumbstick ResizeThumbstick sizing/placement from PlayerModule.
    local thumbstickSize=isSmallScreen and 70 or 120
    local thumbstickPosition=isSmallScreen
        and UDim2.new(0,(thumbstickSize/2)-10,1,-thumbstickSize-20)
        or UDim2.new(0,thumbstickSize/2,1,-thumbstickSize*1.75)

    setProp(joystick,"Size",UDim2.fromOffset(thumbstickSize,thumbstickSize))
    setProp(joystick,"Position",thumbstickPosition)
    outerImage.Size=UDim2.fromOffset(thumbstickSize,thumbstickSize)

    setProp(knob,"Size",UDim2.fromOffset(thumbstickSize/2,thumbstickSize/2))
    -- Keep the idle center identical to Roblox. The bridge will move this Frame
    -- from the same center while the finger is held.
    if getgenv().PCKeyboardTouchBridgeV52 then
        local state=nil
        pcall(function() state=getgenv().PCKeyboardTouchBridgeV52.GetState() end)
        if type(state)~="table" or state.movementTouchActive~=true then
            knob.Position=UDim2.fromOffset(thumbstickSize/2,thumbstickSize/2)
        end
    else
        knob.Position=UDim2.fromOffset(thumbstickSize/2,thumbstickSize/2)
    end

    -- Exact TouchJump ResizeJumpButton sizing/placement from PlayerModule.
    local jumpButtonSize=isSmallScreen and 70 or 120
    local jumpPosition=isSmallScreen
        and UDim2.new(1,-(jumpButtonSize*1.5-10),1,-jumpButtonSize-20)
        or UDim2.new(1,-(jumpButtonSize*1.5-10),1,-jumpButtonSize*1.75)

    setProp(jumpButton,"Size",UDim2.fromOffset(jumpButtonSize,jumpButtonSize))
    setProp(jumpButton,"Position",jumpPosition)
end

applyNativeLayout()

-- Match Roblox's pressed jump sprite.
connections[#connections+1]=jumpButton.InputBegan:Connect(function(input)
    if input.UserInputType==Enum.UserInputType.Touch then
        jumpImage.ImageRectOffset=Vector2.new(146,146)
    end
end)
connections[#connections+1]=jumpButton.InputEnded:Connect(function(input)
    if input.UserInputType==Enum.UserInputType.Touch then
        jumpImage.ImageRectOffset=Vector2.new(1,146)
    end
end)

local function bindCameraViewport()
    if cameraViewportConnection then
        pcall(function() cameraViewportConnection:Disconnect() end)
        cameraViewportConnection=nil
    end
    local camera=Workspace.CurrentCamera
    if camera then
        cameraViewportConnection=camera:GetPropertyChangedSignal("ViewportSize"):Connect(applyNativeLayout)
    end
    applyNativeLayout()
end
bindCameraViewport()
connections[#connections+1]=Workspace:GetPropertyChangedSignal("CurrentCamera"):Connect(bindCameraViewport)

getgenv().PCRobloxNativeVisualV5={
    Version="5.7-exact-roblox-touchthumbstick-touchjump",
    GetState=function()
        local viewport=viewportSize()
        local isSmallScreen=math.min(viewport.X,viewport.Y)<=500
        return {
            thumbstickSheet=THUMBSTICK_SHEET,
            jumpSheet=JUMP_SHEET,
            isSmallScreen=isSmallScreen,
            nativeSize=isSmallScreen and 70 or 120,
            debugHidden=true,
        }
    end,
}
end
modules.posture=(function()
-- Read game-owned signals. The bridge never toggles crouch or fires an emote.
local EVADE_GAME_ID=3647333358
local FLAGS={
    Crouching="crouch",IsCrouching="crouch",Crouched="crouch",IsCrouched="crouch",
    Emoting="emote",IsEmoting="emote",EmotePlaying="emote",PlayingEmote="emote",
    DoingEmote="emote",IsDancing="emote",Dancing="emote",IsTaunting="emote",Taunting="emote",
}
local EMOTE_NAMES={
    ["broom of dom"]=true,["rockin' stride"]=true,["rockin stride"]=true,["zombie stride"]=true,
}

local function animationKind(name)
    name=string.lower((string.gsub(name,"(%l)(%u)","%1 %2")))
    if name=="crouch" or name=="crouching" or name=="crouch idle" or name=="crouch walk" or name=="crouch move" then
        return "crouch"
    end
    if name=="emote" or name=="dance" or name=="taunt" or EMOTE_NAMES[name]
        or string.match(name,"^emote[%s_:%-]") then
        return "emote"
    end
end

local function disconnect(connections)
    for _,connection in ipairs(connections) do connection:Disconnect() end
    table.clear(connections)
end

return function(onChange)
    local player=game:GetService("Players").LocalPlayer
    local gui=assert(player:FindFirstChild("PlayerGui"))
    local session,charSignals,humSignals,animSignals,hudSignals={},{},{},{},{}
    local charFlags,humFlags,tracks={},{},{}
    local character,humanoid,animator,stand
    local keybind,legacyHeld,keybindConnection
    local crouchTracks,emoteTracks=0,0
    local lastSource
    local active=true

    local function readFlag(kind)
        local seen=false
        for name,category in pairs(FLAGS) do
            if category==kind then
                local c=character and character:GetAttribute(name)
                local h=humanoid and humanoid:GetAttribute(name)
                local cValue=charFlags[name]
                local hValue=humFlags[name]
                local cv=cValue and cValue.object.Value
                local hv=hValue and hValue.object.Value
                if c==true or c==1 or h==true or h==1 or cv==true or hv==true then return true end
                if c==false or c==0 or h==false or h==0 or cv==false or hv==false then seen=true end
            end
        end
        if seen then return false end
    end

    local function publish()
        if not active then return end
        local source="unknown"
        if character then
            local crouched=readFlag("crouch")
            local emoting=readFlag("emote")
            if crouched then source="crouch:flag"
            elseif emoting then source="emote:flag"
            elseif crouched==nil and stand and stand.Visible then source="crouch:hud"
            elseif crouched==nil and crouchTracks>0 then source="crouch:animation"
            elseif crouched==nil and legacyHeld==true then source="crouch:keybind"
            elseif emoting==nil and emoteTracks>0 then source="emote:animation"
            elseif crouched==false or emoting==false then source="standing:flag"
            elseif stand then source="standing:hud"
            end
        end
        if source~=lastSource then
            lastSource=source
            onChange(source:sub(1,7)=="crouch:" or source:sub(1,6)=="emote:",source)
        end
    end

    local function trackAnimation(track)
        if tracks[track] then return end
        local kind=animationKind(track.Name)
        if not kind and track.Animation then kind=animationKind(track.Animation.Name) end
        if not kind then return end
        if kind=="crouch" then crouchTracks+=1 else emoteTracks+=1 end
        local connections={}
        tracks[track]=connections
        local function ended()
            if tracks[track]~=connections then return end
            tracks[track]=nil
            disconnect(connections)
            if kind=="crouch" then crouchTracks-=1 else emoteTracks-=1 end
            publish()
        end
        connections[1]=track.Stopped:Connect(ended)
        connections[2]=track.Destroying:Connect(ended)
    end

    local function bindAnimator(value)
        if animator==value then return end
        disconnect(animSignals)
        for _,connections in pairs(tracks) do disconnect(connections) end
        table.clear(tracks)
        crouchTracks,emoteTracks=0,0
        animator=value
        if animator then
            animSignals[1]=animator.AnimationPlayed:Connect(function(track)
                trackAnimation(track)
                publish()
            end)
            local ok,playing=pcall(animator.GetPlayingAnimationTracks,animator)
            if ok then
                for _,track in ipairs(playing) do
                    if track.IsPlaying then trackAnimation(track) end
                end
            end
        end
    end

    local function detachFlags(values)
        for _,entry in pairs(values) do entry.connection:Disconnect() end
        table.clear(values)
    end

    local function bindFlags(owner,connections,values,onChild)
        if not owner then return end
        local function addFlag(child)
            if FLAGS[child.Name] and child:IsA("BoolValue") and not values[child.Name] then
                values[child.Name]={object=child,connection=child:GetPropertyChangedSignal("Value"):Connect(publish)}
            end
        end
        connections[#connections+1]=owner.AttributeChanged:Connect(function(name)
            if FLAGS[name] then publish() end
        end)
        connections[#connections+1]=owner.ChildAdded:Connect(function(child)
            addFlag(child)
            if onChild(child,false) or FLAGS[child.Name] then publish() end
        end)
        connections[#connections+1]=owner.ChildRemoved:Connect(function(child)
            local entry=values[child.Name]
            if entry and entry.object==child then
                entry.connection:Disconnect()
                values[child.Name]=nil
            end
            if onChild(child,true) or entry then publish() end
        end)
        for _,child in ipairs(owner:GetChildren()) do addFlag(child) end
    end

    local function bindHumanoid(value)
        if humanoid==value then return end
        disconnect(humSignals)
        detachFlags(humFlags)
        humanoid=value
        bindAnimator(value and value:FindFirstChildOfClass("Animator"))
        bindFlags(value,humSignals,humFlags,function(child,removing)
            if child:IsA("Animator") then
                if not removing and not animator then bindAnimator(child)
                elseif removing and child==animator then bindAnimator(nil) end
                return true
            end
            return false
        end)
    end

    local function bindCharacter(value)
        disconnect(charSignals)
        detachFlags(charFlags)
        character=value
        legacyHeld=nil
        bindHumanoid(value and value:FindFirstChildOfClass("Humanoid"))
        bindFlags(value,charSignals,charFlags,function(child,removing)
            if child:IsA("Humanoid") then
                if not removing and not humanoid then bindHumanoid(child)
                elseif removing and child==humanoid then bindHumanoid(nil) end
                return true
            end
            return false
        end)
        publish()
    end

    local function refreshHud(excluded)
        local controls=gui:FindFirstChild("ControlsGui",true)
        local frame=controls and controls:FindFirstChild("PCFrame",true)
        local value=frame and frame:FindFirstChild("Stand",true)
        -- DescendantRemoving can fire before the old hierarchy is unlinked.
        if excluded and value then
            local node=value
            while node do
                if node==excluded then value=nil break end
                node=node.Parent
            end
        end
        if value and not value:IsA("GuiObject") then value=nil end
        if stand==value then return end
        disconnect(hudSignals)
        stand=value
        if stand then hudSignals[1]=stand:GetPropertyChangedSignal("Visible"):Connect(publish) end
        publish()
    end

    local function refreshKeybind(excluded)
        local scripts=player:FindFirstChild("PlayerScripts")
        local events=scripts and scripts:FindFirstChild("Events")
        local value=events and events:FindFirstChild("KeybindUsed")
        if value and (excluded==scripts or excluded==events or excluded==value or not value:IsA("BindableEvent")) then
            value=nil
        end
        if keybind==value then return end
        if keybindConnection then keybindConnection:Disconnect() keybindConnection=nil end
        keybind,legacyHeld=value,nil
        if keybind then
            keybindConnection=keybind.Event:Connect(function(action,held)
                if active and character and action=="Crouch" and type(held)=="boolean" then
                    legacyHeld=held
                    publish()
                end
            end)
        end
        publish()
    end

    if game.GameId==EVADE_GAME_ID then
        local function isKeybindNode(node)
            return node.Name=="PlayerScripts" or node.Name=="Events" or node.Name=="KeybindUsed"
        end
        session[#session+1]=player.DescendantAdded:Connect(function(node)
            if isKeybindNode(node) then refreshKeybind() end
        end)
        session[#session+1]=player.DescendantRemoving:Connect(function(node)
            if isKeybindNode(node) then refreshKeybind(node) end
        end)
        refreshKeybind()
        local function isHudNode(node)
            return node.Name=="ControlsGui" or node.Name=="PCFrame" or node.Name=="Stand"
        end
        session[#session+1]=gui.DescendantAdded:Connect(function(node)
            if isHudNode(node) then refreshHud() end
        end)
        session[#session+1]=gui.DescendantRemoving:Connect(function(node)
            if isHudNode(node) then refreshHud(node) end
        end)
        refreshHud()
    end
    session[#session+1]=player.CharacterAdded:Connect(bindCharacter)
    session[#session+1]=player.CharacterRemoving:Connect(function(value)
        if character==value then bindCharacter(nil) end
    end)
    bindCharacter(player.Character)

    return function()
        if not active then return end
        active=false
        disconnect(session)
        disconnect(hudSignals)
        if keybindConnection then keybindConnection:Disconnect() keybindConnection=nil end
        keybind,stand=nil,nil
        bindCharacter(nil)
    end
end
end)()
modules.bridge=(function()
-- UI and sector geometry derived from the preserved V3.1 bridge.
return function(watchPosture)
    local Players=game:GetService("Players")
    local RunService=game:GetService("RunService")
    local inputService=game:GetService("UserInputService")
    -- Synthetic keyboard input uses keypress/keyrelease from Delta.
    local player=Players.LocalPlayer
    local playerGui=assert(player:FindFirstChild("PlayerGui"))
    local env=getgenv()
    local BIND_NAME="__PCKeyboardTouchBridgeV52"
    local GUI_NAME="PCKeyboardTouchBridgeV52Overlay"
    local PRESS_THRESHOLD=0.30
    local KEY_CODES={Enum.KeyCode.W,Enum.KeyCode.A,Enum.KeyCode.S,Enum.KeyCode.D}
    local KEY_BITS={1,2,4,8}
    local CHORD_BITS={["-"]=0,W=1,A=2,S=4,D=8,["W+A"]=3,["W+D"]=9,
        ["W+A+D"]=11,["A+D"]=10,["A+S"]=6,["S+D"]=12}
    local BIT_CHORD={}
    for bits=0,15 do
        local names={}
        for index,name in ipairs({"W","A","S","D"}) do
            if bit32.btest(bits,KEY_BITS[index]) then names[#names+1]=name end
        end
        BIT_CHORD[bits]=#names==0 and "-" or table.concat(names,"+")
    end
    local STANDING={A="A",D="D",W="W+A+D",["W+A+D"]="W+A+D"}
    local LOW={["W+A"]="A",["W+D"]="D"}

    local previous=env.__PCKeyboardTouchBridgeV52Cleanup
    if type(previous)=="function" then previous() end
    local oldGui=playerGui:FindFirstChild(GUI_NAME)
    if oldGui then oldGui:Destroy() end

    local gui=Instance.new("ScreenGui")
    gui.Name=GUI_NAME
    gui.ResetOnSpawn=false
    gui.IgnoreGuiInset=true
    gui.DisplayOrder=10020
    gui.Parent=playerGui

    local joystick=Instance.new("TextButton")
    joystick.Name="PCJoystick"
    joystick.Text=""
    joystick.AutoButtonColor=false
    joystick.Active=true
    joystick.BackgroundColor3=Color3.fromRGB(55,55,55)
    joystick.BackgroundTransparency=0.48
    joystick.BorderSizePixel=0
    joystick.AnchorPoint=Vector2.new(0,1)
    joystick.Position=UDim2.new(0,42,1,-42)
    joystick.Size=UDim2.fromOffset(132,132)
    joystick.ZIndex=20
    joystick.Parent=gui
    local joystickCorner=Instance.new("UICorner")
    joystickCorner.CornerRadius=UDim.new(1,0)
    joystickCorner.Parent=joystick
    local joystickStroke=Instance.new("UIStroke")
    joystickStroke.Thickness=3
    joystickStroke.Transparency=0.35
    joystickStroke.Parent=joystick

    local knob=Instance.new("Frame")
    knob.Name="Knob"
    knob.BackgroundColor3=Color3.fromRGB(205,205,205)
    knob.BackgroundTransparency=0.22
    knob.BorderSizePixel=0
    knob.AnchorPoint=Vector2.new(0.5,0.5)
    knob.Position=UDim2.fromScale(0.5,0.5)
    knob.Size=UDim2.fromOffset(54,54)
    knob.ZIndex=21
    knob.Parent=joystick
    local knobCorner=Instance.new("UICorner")
    knobCorner.CornerRadius=UDim.new(1,0)
    knobCorner.Parent=knob

    local jumpButton=Instance.new("TextButton")
    jumpButton.Name="PCJump"
    jumpButton.Text="↑"
    jumpButton.Font=Enum.Font.GothamBold
    jumpButton.TextSize=35
    jumpButton.TextColor3=Color3.fromRGB(225,225,225)
    jumpButton.AutoButtonColor=false
    jumpButton.Active=true
    jumpButton.BackgroundColor3=Color3.fromRGB(55,55,55)
    jumpButton.BackgroundTransparency=0.46
    jumpButton.BorderSizePixel=0
    jumpButton.AnchorPoint=Vector2.new(1,1)
    jumpButton.Position=UDim2.new(1,-52,1,-122)
    jumpButton.Size=UDim2.fromOffset(86,86)
    jumpButton.ZIndex=20
    jumpButton.Parent=gui
    local jumpCorner=Instance.new("UICorner")
    jumpCorner.CornerRadius=UDim.new(1,0)
    jumpCorner.Parent=jumpButton
    local jumpStroke=Instance.new("UIStroke")
    jumpStroke.Thickness=3
    jumpStroke.Transparency=0.35
    jumpStroke.Parent=jumpButton

    local enabled=true
    local acceptingInput=true
    local connections={}
    local unwatch
    local touch,center
    local radius=46
    local x,z=0,0
    local low,postureSource=false,"unknown"
    local reverseStrafeSide
    local target,applied,pressed="-","-",0
    local retryAt
    local jumpTouch
    local jumpConnection,jumpDeadline
    local spaceDown=false
    local jumpMacroEnabled=true
    local jumpRepeatAttempts=0
    local jumpRepeatFailures=0
    local JUMP_BURST_SECONDS=0.200
    local knobTarget,knobOffset=Vector2.zero,Vector2.zero
    local knobSize=joystick.AbsoluteSize
    local knobReach=math.max(1,math.min(knobSize.X,knobSize.Y)/2)
    local lastKnobX,lastKnobY
    local visualDebt,visualSlowScore,knobSkipped=0,0,0
    local movementCaptures,movementUpdates,keyEvents,jumpRequests,jumpPulses=0,0,0,0,0
    local evaluations,knobWrites,keyErrors=0,0,0

    local function sendKey(code,down)
        local ok=pcall(function()
            if down then
                keypress(code)
            else
                keyrelease(code)
            end
        end)
        if ok then keyEvents+=1 else keyErrors+=1 end
        return ok
    end

    local function applyChord(chord,now)
        applied=chord
        local wanted=CHORD_BITS[chord]
        if pressed==wanted then retryAt=nil return end
        -- Release the old side before pressing its opposite to prevent an A+D overlap.
        local oppositeSideSwap=(bit32.btest(pressed,2) and bit32.btest(wanted,8))
            or (bit32.btest(pressed,8) and bit32.btest(wanted,2))
        if oppositeSideSwap then
            for i,code in ipairs(KEY_CODES) do
                local bit=KEY_BITS[i]
                if (bit==2 or bit==8) and bit32.btest(pressed,bit)
                    and not bit32.btest(wanted,bit) then
                    if sendKey(code,false) then
                        pressed=bit32.band(pressed,bit32.bnot(bit))
                    else
                        retryAt=now+1/30
                        return
                    end
                end
            end
        end
        -- Preserve add-before-remove for ordinary chord changes.
        for i,code in ipairs(KEY_CODES) do
            local bit=KEY_BITS[i]
            if bit32.btest(wanted,bit) and not bit32.btest(pressed,bit) and sendKey(code,true) then
                pressed=bit32.bor(pressed,bit)
            end
        end
        for i,code in ipairs(KEY_CODES) do
            local bit=KEY_BITS[i]
            if bit32.btest(pressed,bit) and not bit32.btest(wanted,bit) and sendKey(code,false) then
                pressed=bit32.band(pressed,bit32.bnot(bit))
            end
        end
        retryAt=pressed~=wanted and now+1/30 or nil
    end

    local function chooseSector(now)
        local ax,az=math.abs(x),math.abs(z)
        local magnitudeSquared=x*x+z*z
        local horizontal=x<0 and "A" or "D"
        if magnitudeSquared<PRESS_THRESHOLD^2 then
            reverseStrafeSide=nil
            return "-"
        end
        if az<=0.0001 then return horizontal end

        local ratio=ax/az
        if z<0 then
            reverseStrafeSide=nil
            if ax<=0.0001 then return "W" end
            if ratio<=0.34 then return "W+A+D" end
            if magnitudeSquared>=0.55^2 and ratio<=2.20 then
                return horizontal=="A" and "W+A" or "W+D"
            end
            if ratio<=1 then return "W" end
        else
            -- Reverse-bhop strafe input: keep S + the chosen lateral key
            -- through minor analog jitter while jump is held.
            if jumpTouch and z>0.22 then
                if reverseStrafeSide and
                    ((reverseStrafeSide=="A" and x>0.12)
                    or (reverseStrafeSide=="D" and x< -0.12)
                    or ratio<0.27) then
                    reverseStrafeSide=nil
                end
                if not reverseStrafeSide and ax>=0.12 and ratio>=0.42 then
                    reverseStrafeSide=horizontal
                end
                if reverseStrafeSide and ratio<=3.20 then
                    return reverseStrafeSide=="A" and "A+S" or "S+D"
                end
            else
                reverseStrafeSide=nil
            end
            if ratio<0.65 then return "S" end
            if ratio<=1.54 then return horizontal=="A" and "A+S" or "S+D" end
        end
        return horizontal
    end

    local function refreshKeys(now,modeChanged)
        evaluations+=1
        local sector=chooseSector(now)
        local mapped=(low and LOW or STANDING)[sector] or sector
        if mapped==target and not modeChanged then return end

        target=mapped
        -- Overhaul already provides its own transition timing; send the chord immediately.
        applyChord(mapped,now)
    end

    local config=env.PCMovementV32Config
    if type(config)=="table" and config.Profile==true and debug.profilebegin and debug.profileend then
        local evaluate=refreshKeys
        refreshKeys=function(now,modeChanged)
            debug.profilebegin("PC Movement V3.2 / Joystick")
            evaluate(now,modeChanged)
            debug.profileend()
        end
    end

    local function writeKnob()
        local px=math.floor(knobSize.X/2+knobOffset.X+0.5)
        local py=math.floor(knobSize.Y/2+knobOffset.Y+0.5)
        if px==lastKnobX and py==lastKnobY then knobSkipped+=1 return end
        lastKnobX,lastKnobY=px,py
        knob.Position=UDim2.fromOffset(px,py)
        knobWrites+=1
    end

    local function updateKnobTarget(dx,dy)
        local reach=knobReach
        local distanceSquared=dx*dx+dy*dy
        local scale=distanceSquared>reach*reach and reach/math.sqrt(distanceSquared) or 1
        knobTarget=Vector2.new(dx*scale,dy*scale)
    end

    local function updateMovement(position,begin)
        local dx,dy=position.X-center.X,position.Y-center.Y
        local newX,newZ=dx/radius,dy/radius
        if not begin and newX==x and newZ==z then return end
        x,z=newX,newZ
        movementUpdates+=1
        updateKnobTarget(dx,dy)
        if begin then
            knobOffset=knobTarget
            visualDebt=0
            writeKnob()
        end
        refreshKeys(os.clock(),false)
    end

    local function releaseMovement(now)
        local owned=touch~=nil
        touch,center=nil,nil
        x,z=0,0
        reverseStrafeSide=nil
        target="-"
        applyChord("-",now)
        if owned then
            knobTarget,knobOffset=Vector2.zero,Vector2.zero
            lastKnobX,lastKnobY=nil,nil
            visualDebt=0
            knob.Position=UDim2.fromScale(0.5,0.5)
            knobWrites+=1
        end
    end

    -- Original V3.2 200ms jump burst: immediate Space up/down pulse,
    -- then repeat the same pulse on Heartbeat until the 200ms deadline.
    local function pulseJump()
        if sendKey(Enum.KeyCode.Space,false) then spaceDown=false
        else jumpRepeatFailures+=1 end
        if sendKey(Enum.KeyCode.Space,true) then spaceDown=true
        else jumpRepeatFailures+=1 end
        jumpPulses+=1
        jumpRepeatAttempts+=1
    end

    local function stopJump()
        jumpDeadline=nil
        if jumpConnection then
            jumpConnection:Disconnect()
            jumpConnection=nil
        end
        jumpTouch=nil
        reverseStrafeSide=nil
        if touch then refreshKeys(os.clock(),false) end
        if spaceDown and sendKey(Enum.KeyCode.Space,false) then spaceDown=false end
    end

    local function releaseJumpTouch(input)
        if input~=jumpTouch then return end
        jumpTouch=nil
        reverseStrafeSide=nil
        if touch then refreshKeys(os.clock(),false) end
        -- Do not cancel the 200ms pulse window when the finger lifts.
    end

    local function requestJump(input)
        if not jumpMacroEnabled or jumpTouch then return end
        jumpTouch=input
        jumpRequests+=1
        if touch then refreshKeys(os.clock(),false) end
        jumpDeadline=os.clock()+JUMP_BURST_SECONDS
        pulseJump()
        if not jumpConnection then
            jumpConnection=RunService.Heartbeat:Connect(function()
                if not jumpDeadline then return end
                if os.clock()>=jumpDeadline then
                    stopJump()
                else
                    pulseJump()
                end
            end)
        end
    end

    local function resetInput()
        releaseMovement(os.clock())
        stopJump()
    end

    local function containsPoint(control,position)
        if not control.Parent then return false end
        local p,s=control.AbsolutePosition,control.AbsoluteSize
        return position.X>=p.X and position.X<=p.X+s.X
            and position.Y>=p.Y and position.Y<=p.Y+s.Y
    end

    local api={}
    local function cleanup()
        if not enabled then return end
        enabled=false
        RunService:UnbindFromRenderStep(BIND_NAME)
        for _,connection in ipairs(connections) do connection:Disconnect() end
        table.clear(connections)
        if unwatch then unwatch() end
        resetInput()
        -- Give a transient injection failure one last chance before releasing ownership.
        if pressed~=0 then applyChord("-",os.clock()) end
        if spaceDown then stopJump() end
        gui:Destroy()
        if env.PCKeyboardTouchBridgeV52==api then env.PCKeyboardTouchBridgeV52=nil end
        if env.__PCKeyboardTouchBridgeV52Cleanup==cleanup then env.__PCKeyboardTouchBridgeV52Cleanup=nil end
    end
    env.__PCKeyboardTouchBridgeV52Cleanup=cleanup

    connections[#connections+1]=inputService.InputBegan:Connect(function(input)
        if not enabled or not acceptingInput or gui.Parent~=playerGui or input.UserInputType~=Enum.UserInputType.Touch then return end
        local position=input.Position
        if containsPoint(joystick,position) then
            if touch then return end
            touch=input
            local size=joystick.AbsoluteSize
            center=joystick.AbsolutePosition+size/2
            radius=math.max(46,math.min(size.X,size.Y)*0.42)
            movementCaptures+=1
            updateMovement(position,true)
        elseif containsPoint(jumpButton,position) then
            requestJump(input)
        end
    end)

    connections[#connections+1]=inputService.InputChanged:Connect(function(input)
        if not enabled then return end
        if input==touch then
            if input.UserInputState==Enum.UserInputState.Cancel then
                releaseMovement(os.clock())
            else
                updateMovement(input.Position,false)
            end
        elseif input==jumpTouch and input.UserInputState==Enum.UserInputState.Cancel then
            releaseJumpTouch(input)
        end
    end)

    connections[#connections+1]=inputService.InputEnded:Connect(function(input)
        if not enabled then return end
        if input==touch then
            if input.UserInputState~=Enum.UserInputState.Cancel then updateMovement(input.Position,false) end
            releaseMovement(os.clock())
        elseif input==jumpTouch then
            releaseJumpTouch(input)
        end
    end)
    connections[#connections+1]=inputService.WindowFocusReleased:Connect(resetInput)
    connections[#connections+1]=player.CharacterRemoving:Connect(resetInput)
    connections[#connections+1]=joystick:GetPropertyChangedSignal("AbsoluteSize"):Connect(function()
        knobSize=joystick.AbsoluteSize
        knobReach=math.max(1,math.min(knobSize.X,knobSize.Y)/2)
        lastKnobX,lastKnobY=nil,nil
        if touch then
            updateKnobTarget(x*radius,z*radius)
            writeKnob()
        end
    end)

    unwatch=watchPosture(function(isLow,source)
        if not enabled then return end
        postureSource=source
        if low~=isLow then
            low=isLow
            if touch then refreshKeys(os.clock(),true) end
        end
    end)

    RunService:BindToRenderStep(BIND_NAME,Enum.RenderPriority.Input.Value+8,function(dt)
        if not enabled then return end
        if retryAt then
            local now=os.clock()
            if now>=retryAt then applyChord(applied,now) end
        end
        -- Visual-only adaptive cadence; movement key events are sent immediately.
        local visualDt=dt or 1/60
        if visualDt>1/40 then
            visualSlowScore=math.min(6,visualSlowScore+1)
        elseif visualDt<1/52 then
            visualSlowScore=math.max(0,visualSlowScore-1)
        end
        if touch and (knobOffset~=knobTarget or visualDebt>0) then
            local step=math.clamp(visualDt,0,0.05)
            if knobOffset~=knobTarget then
                knobOffset=knobOffset:Lerp(knobTarget,1-math.exp(-step/0.040))
                if (knobOffset-knobTarget).Magnitude<0.06 then knobOffset=knobTarget end
            end
            visualDebt+=math.max(0,visualDt)
            local interval=visualSlowScore>=3 and 1/12 or 0
            if visualDebt>=interval or knobOffset==knobTarget then
                writeKnob()
                visualDebt=0
            else
                knobSkipped+=1
            end
        end
    end)

    api.SuspendInput=function()
        if not enabled or not acceptingInput then return end
        acceptingInput=false
        resetInput()
    end
    api.Version="3.2.4-overhaul-immediate-side-input"
    api.SetJumpMacro=function(value)
        jumpMacroEnabled=value==true
        if not jumpMacroEnabled then stopJump() end
        return jumpMacroEnabled
    end
    api.OwnsTouch=function(input) return (touch~=nil and touch==input) or (jumpTouch~=nil and jumpTouch==input) end
    api.ReadMovement=function()
        return BIT_CHORD[pressed],x,z,false,jumpPulses
    end
    api.GetState=function()
        return {chord=BIT_CHORD[pressed],analogX=x,analogZ=z,sweepActive=false,
            railInput="input-only-no-side-latch-no-physics",sideTransition="immediate",
            reverseBhopActive=jumpTouch~=nil and z>0.22,
            reverseStrafeSide=reverseStrafeSide,
            movementTouchActive=touch~=nil,movementTouch=touch,movementCaptures=movementCaptures,
            movementUpdates=movementUpdates,keyEvents=keyEvents,keyErrors=keyErrors,jumpRequests=jumpRequests,
            jumpPulses=jumpPulses,bufferedJumpCount=0,jumpActive=jumpConnection~=nil or spaceDown,
            jumpMacroEnabled=jumpMacroEnabled,jumpRepeatAttempts=jumpRepeatAttempts,
            jumpRepeatFailures=jumpRepeatFailures,jumpBurstSeconds=JUMP_BURST_SECONDS,
            directPlayerMove=false,visibleJoystick=true,movementHalf=0.80,
            mode=low and "crouch-or-emote" or "standing",postureSource=postureSource,
            sectorEvaluations=evaluations,knobWrites=knobWrites,knobSkipped=knobSkipped,
            visualRateLimited=visualSlowScore>=3}
    end
    env.PCKeyboardTouchBridgeV52=api
    return api
end
end)()
modules.cursor=function(...)
-- Cursor appearance only. Never changes input capability, position or behavior.
local UserInputService=game:GetService("UserInputService")
local Players=game:GetService("Players")
local env=getgenv()
local previousCleanup=env.__PCCursorVisualV31Cleanup
if type(previousCleanup)=="function" then previousCleanup() end

local previous=UserInputService.MouseIconEnabled
assert(type(previous)=="boolean","MouseIconEnabled unavailable")
local running,hidden=true,true
local connections={}
local resets=0
local lastError=nil
local function enforce()
    if not running or not hidden then return end
    local ok,message=pcall(function()
        if UserInputService.MouseIconEnabled then
            UserInputService.MouseIconEnabled=false
            resets+=1
        end
    end)
    if not ok then lastError=tostring(message) end
end
local function restore()
    if UserInputService.MouseIconEnabled==false then UserInputService.MouseIconEnabled=previous end
end
local api={}
function api.SetEnabled(value)
    if not running then return false,"stopped" end
    hidden=value~=false
    if hidden then enforce() else pcall(restore) end
    return hidden
end
function api.GetState()
    return {enabled=running and hidden,visualOnly=true,mouseIconEnabled=UserInputService.MouseIconEnabled,
        hiddenResets=resets,lastError=lastError}
end
local cleanup
cleanup=function()
    if not running then return end
    running=false
    for _,connection in ipairs(connections) do pcall(function() connection:Disconnect() end) end
    pcall(restore)
    if env.PCCursorVisualV31==api then env.PCCursorVisualV31=nil end
    if env.__PCCursorVisualV31Cleanup==cleanup then env.__PCCursorVisualV31Cleanup=nil end
end
api.Stop=cleanup
local ok,message=pcall(function()
    connections[#connections+1]=UserInputService:GetPropertyChangedSignal("MouseIconEnabled"):Connect(enforce)
    connections[#connections+1]=Players.LocalPlayer.CharacterAdded:Connect(enforce)
    enforce()
end)
if not ok then cleanup() error(message) end
env.PCCursorVisualV31=api
env.__PCCursorVisualV31Cleanup=cleanup
return api
end
local start=(function()
-- The packer passes the preserved components as local functions. No module fetches.
return function(modules)
    local env=getgenv()
    -- Do not silently reuse a running Assist build: that invalidates this A/B test.
    if env.PCMovementV32 then
        local existing=env.PCMovementV32
        if type(existing)=="table" and existing.Version=="3.2.4-overhaul-delta-pure-side-200ms-jump" then
            return existing
        end
        error("PC Movement is already running. Rejoin before the no-Assist test.",0)
    end
    if env.__PCMovementV31PreservedInstall then
        return nil,"A instalação anterior de PC Movement ainda está em andamento."
    end

    local players=game:GetService("Players")
    local api={Version="3.2.4-overhaul-delta-pure-side-200ms-jump"}
    local state="starting"
    local phaseBusy=true
    local stopRequested=false
    local lease={}
    local stopSlots={}
    local playerGui,overlay,joystick,knob,jump,repairJob,repairConnection
    local repairs,repairFailures=0,0
    local assistMode="disabled"
    local cursorError
    local LEGACY_OWNERS={"PCMovementAssistV31Preserved","PCMovementAssistV31","PCMovementAssistV3",
        "PCMovementAssistV2","PCMovementRebuild"}
    local LEGACY_SLOTS={"__PCCursorVisualV31Cleanup","__PCModeLockCleanup","__PCRobloxNativeVisualV5Cleanup",
        "__PCKeyboardTouchBridgeV52Cleanup","__PCKeyboardControllerWakeV5Cleanup",
        "__PCCameraTouchRightHalfGateV5Cleanup","__LegacyGridContactAssistV1Cleanup",
        "__PCCrouchToggleV59Cleanup","__PCIndependentJoystickCleanup","__PCKeyboardTouchBridgeV5Cleanup",
        "__PCSelectiveWASDCleanup","__PCClassicNativeKeysV3Cleanup","__PCClassicNativeKeysCleanup","__PCClassicWASDCleanup"}
    local LOCK="__PCModeLockCleanup"
    local WAKE="__PCKeyboardControllerWakeV5Cleanup"
    local CAMERA="__PCCameraTouchRightHalfGateV5Cleanup"
    local BRIDGE="__PCKeyboardTouchBridgeV52Cleanup"
    local VISUAL="__PCRobloxNativeVisualV5Cleanup"
    local CURSOR="__PCCursorVisualV31Cleanup"
    local ASSIST="__LegacyGridContactAssistV1Cleanup"
    local OVERLAY="PCKeyboardTouchBridgeV52Overlay"

    local function disconnectSlot(slot)
        local owned=stopSlots[slot]
        stopSlots[slot]=nil
        if owned and env[slot]==owned then
            local ok,message=pcall(owned)
            if not ok then warn("[PC Movement V3.2] cleanup "..slot..": "..tostring(message)) end
        end
    end

    local function freeLease()
        if env.__PCMovementV31PreservedInstall==lease then env.__PCMovementV31PreservedInstall=nil end
    end

    local function teardown()
        if repairConnection then repairConnection:Disconnect() repairConnection=nil end
        if repairJob then task.cancel(repairJob) repairJob=nil end
        for _,slot in ipairs({CURSOR,ASSIST,VISUAL,BRIDGE,CAMERA,WAKE,LOCK}) do disconnectSlot(slot) end
        overlay,joystick,knob,jump=nil,nil,nil,nil
        freeLease()
        if env.PCMovementV32==api then env.PCMovementV32=nil end
        if env.PCMovementAssistV31Preserved==api then env.PCMovementAssistV31Preserved=nil end
        if env.PCMovementAssistV31==api then env.PCMovementAssistV31=nil end
        state="stopped"
    end

    function api.Stop()
        if stopRequested then return end
        stopRequested=true
        state="stopping"
        if not phaseBusy then teardown() end
    end

    local function checkActive()
        if stopRequested then error("instalação cancelada",0) end
    end

    local function install(slot,init,...)
        checkActive()
        local before=env[slot]
        local ok,message=pcall(init,...)
        if type(env[slot])=="function" and env[slot]~=before then stopSlots[slot]=env[slot] end
        if not ok then error(message,0) end
        checkActive()
    end

    local function installOverlay()
        disconnectSlot(VISUAL)
        disconnectSlot(BRIDGE)
        install(BRIDGE,modules.bridge,modules.posture)
        install(VISUAL,modules.visual)
        overlay=assert(playerGui:FindFirstChild(OVERLAY))
        joystick=assert(overlay:FindFirstChild("PCJoystick"))
        knob=assert(joystick:FindFirstChild("Knob"))
        jump=assert(overlay:FindFirstChild("PCJump"))
    end

    local function callComponent(slot,name,method,...)
        if not stopSlots[slot] or env[slot]~=stopSlots[slot] then return nil end
        local object=env[name]
        if type(object)=="table" and type(object[method])=="function" then
            return object[method](...)
        end
    end

    function api.GetState()
        return {version="3.2",build=api.Version,status=state,repairs=repairs,repairFailures=repairFailures,
            assistMode=assistMode,cursorError=cursorError,bridge=callComponent(BRIDGE,"PCKeyboardTouchBridgeV52","GetState"),
            assist=callComponent(ASSIST,"LegacyGridContactAssistV1","GetState"),pcLock=callComponent(LOCK,"PCModeLock","GetState"),
            keyboardWake=callComponent(WAKE,"PCKeyboardControllerWakeV5","GetState"),
            cameraGate=callComponent(CAMERA,"PCCameraTouchRightHalfGateV5","GetState")}
    end

    function api.SetCursorHidden(value)
        return callComponent(CURSOR,"PCCursorVisualV31","SetEnabled",value)
    end
    function api.SetDiagnostics(value)
        return false,"Grid Assist is not installed in this test build"
    end
    function api.ExportDiagnostics(filename)
        return false,"Grid Assist is not installed in this test build"
    end
    function api.SetAssistMode(target)
        -- Do not permit Assist to be re-enabled in this controlled comparison.
        return false,"Grid Assist intentionally disabled for A/B test"
    end

    local function scheduleRepair(delay)
        if repairJob or state~="running" then return end
        repairJob=task.delay(delay,function()
            repairJob=nil
            if state~="running" then return end
            if phaseBusy then scheduleRepair(0.25) return end
            phaseBusy=true
            env.__PCMovementV31PreservedInstall=lease
            local ok,message=pcall(installOverlay)
            phaseBusy=false
            freeLease()
            if stopRequested then teardown() return end
            if ok then
                repairs+=1
                repairFailures=0
            else
                disconnectSlot(VISUAL)
                disconnectSlot(BRIDGE)
                repairFailures+=1
                warn("[PC Movement V3.2] UI repair: "..tostring(message))
                if repairFailures<3 then scheduleRepair(3) end
            end
        end)
    end

    env.PCMovementV32=api
    env.__PCMovementV31PreservedInstall=lease
    local ok,message=pcall(function()
        for _,name in ipairs(LEGACY_OWNERS) do
            local owner=env[name]
            if type(owner)=="table" and type(owner.Stop)=="function" then pcall(owner.Stop) end
        end
        env.__PCMovementAssistV2Token=nil
        env.__PCMovementAssistV3Token=nil
        env.__PCMovementAssistV31Token=nil
        for _,slot in ipairs(LEGACY_SLOTS) do
            if type(env[slot])=="function" then pcall(env[slot]) end
        end
        env.PCMovementAssistV31Preserved=api
        env.PCMovementAssistV31=api

        local deadline=os.clock()+15
        local player,playerModule
        repeat
            checkActive()
            player=players.LocalPlayer
            playerGui=player and player:FindFirstChild("PlayerGui")
            local scripts=player and player:FindFirstChild("PlayerScripts")
            playerModule=scripts and scripts:FindFirstChild("PlayerModule")
            if playerGui and playerModule then break end
            if os.clock()>=deadline then error("PlayerGui/PlayerModule unavailable after 15 seconds") end
            task.wait(0.05)
        until false
        for _,object in ipairs(playerGui:GetDescendants()) do
            if object:IsA("UIScale") and object.Name=="PCCrouchPressVisualV59" then object:Destroy() end
        end
        install(LOCK,modules.lock,function() return not stopRequested end)
        install(CAMERA,modules.camera)
        install(WAKE,modules.wake)
        installOverlay()
        -- A/B control: intentionally do not install light or original Grid Assist.
        -- No rail raycasts, overlap scans, artificial velocity writes or facing edits.
        assistMode="disabled"
        local cursorOK,reason=pcall(install,CURSOR,modules.cursor)
        if not cursorOK then
            checkActive()
            disconnectSlot(CURSOR)
            cursorError=tostring(reason)
            warn("[PC Movement V3.2] cursor: "..cursorError)
        end
        repairConnection=playerGui.DescendantRemoving:Connect(function(node)
            if not overlay then return end
            if node==overlay or node==joystick or node==knob or node==jump then
                callComponent(BRIDGE,"PCKeyboardTouchBridgeV52","SuspendInput")
                scheduleRepair(1.25)
            end
        end)
    end)
    phaseBusy=false
    freeLease()
    if not ok or stopRequested then
        teardown()
        if stopRequested then return nil,"instalação cancelada" end
        error(message,0)
    end
    state="running"
    return api
end
end)()
return start(modules)
