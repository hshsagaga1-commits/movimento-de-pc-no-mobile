-- PC Movement | Diagnostico da virada original
-- Somente leitura: nao altera CFrame, AutoRotate, MoveDirection ou inputs.
-- Execute junto do PC Movement no Delta Executor.

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local HttpService = game:GetService("HttpService")
local UserInputService = game:GetService("UserInputService")
local CoreGui = game:GetService("CoreGui")

local player = Players.LocalPlayer
local running = false
local samples = {}
local startedAt = nil
local elapsed = 0
local sampleAccumulator = 0
local SAMPLE_INTERVAL = 0.05 -- 20 amostras por segundo
local lastYaw = nil
local unwrappedYaw = 0
local lastSampleTime = nil
local connections = {}

local function getCharacterParts()
    local character = player.Character
    if not character then return nil, nil, nil end
    return character, character:FindFirstChildOfClass("Humanoid"), character:FindFirstChild("HumanoidRootPart")
end

local function yawOf(cf)
    local look = cf.LookVector
    return math.atan2(-look.X, -look.Z)
end

local function wrapAngle(a)
    return (a + math.pi) % (2 * math.pi) - math.pi
end

local function getAnimations(humanoid)
    local result = {}
    if not humanoid then return result end
    local ok, tracks = pcall(function()
        return humanoid:GetPlayingAnimationTracks()
    end)
    if not ok then return result end

    for _, track in ipairs(tracks) do
        local id = ""
        pcall(function() id = track.Animation and track.Animation.AnimationId or "" end)
        table.insert(result, {
            id = id,
            name = track.Name or "",
            speed = track.Speed or 0,
            weight = track.WeightCurrent or 0,
            priority = tostring(track.Priority)
        })
    end
    return result
end

local function vector(v)
    return { x = v.X, y = v.Y, z = v.Z }
end

local function takeSample()
    local character, humanoid, root = getCharacterParts()
    if not humanoid or not root then return end

    local now = os.clock()
    local yaw = yawOf(root.CFrame)
    if lastYaw == nil then
        lastYaw = yaw
        unwrappedYaw = yaw
    else
        unwrappedYaw = unwrappedYaw + wrapAngle(yaw - lastYaw)
        lastYaw = yaw
    end

    local dt = lastSampleTime and math.max(now - lastSampleTime, 0.0001) or 0
    local angularSpeed = 0
    if dt > 0 and #samples > 0 then
        local previous = samples[#samples]
        angularSpeed = (unwrappedYaw - previous.yaw_unwrapped) / dt
    end
    lastSampleTime = now

    local camera = workspace.CurrentCamera
    local cameraYaw = camera and yawOf(camera.CFrame) or nil
    local state = "Unknown"
    pcall(function() state = tostring(humanoid:GetState()) end)

    table.insert(samples, {
        t = startedAt and (now - startedAt) or 0,
        wall_time_ms = DateTime.now().UnixTimestampMillis,
        yaw = yaw,
        yaw_unwrapped = unwrappedYaw,
        angular_speed_rad_s = angularSpeed,
        angular_speed_deg_s = math.deg(angularSpeed),
        root_position = vector(root.Position),
        root_velocity = vector(root.AssemblyLinearVelocity),
        root_angular_velocity = vector(root.AssemblyAngularVelocity),
        move_direction = vector(humanoid.MoveDirection),
        camera_yaw = cameraYaw,
        auto_rotate = humanoid.AutoRotate,
        walk_speed = humanoid.WalkSpeed,
        state = state,
        floor_material = tostring(humanoid.FloorMaterial),
        platform_stand = humanoid.PlatformStand,
        seated = humanoid.Sit,
        animations = getAnimations(humanoid)
    })
end

local function setStatus(label, value)
    if label then label.Text = value end
end

local function saveJson(statusLabel)
    if #samples == 0 then
        setStatus(statusLabel, "Sem dados. Aperte INICIAR primeiro.")
        return
    end

    local _, humanoid, root = getCharacterParts()
    local payload = {
        format = "PCMovementTurnDiagnostic",
        version = 1,
        description = "Leitura passiva da rotacao e movimento do personagem. Nenhum controle do jogo foi alterado.",
        created_at_ms = DateTime.now().UnixTimestampMillis,
        sample_interval_ms = SAMPLE_INTERVAL * 1000,
        sample_count = #samples,
        duration_seconds = samples[#samples].t or 0,
        character = player.Character and player.Character.Name or nil,
        final_auto_rotate = humanoid and humanoid.AutoRotate or nil,
        root_available_at_save = root ~= nil,
        samples = samples
    }

    local encoded = HttpService:JSONEncode(payload)
    local filename = "PCMovement_TurnDiagnostic.json"
    local ok, err = pcall(function()
        assert(type(writefile) == "function", "writefile indisponivel neste executor")
        writefile(filename, encoded)
    end)

    if ok then
        setStatus(statusLabel, "JSON salvo: " .. filename .. " (" .. #samples .. " amostras)")
    else
        setStatus(statusLabel, "Falha ao salvar: " .. tostring(err))
    end
end

local gui = Instance.new("ScreenGui")
gui.Name = "PCMovementTurnDiagnostic"
gui.ResetOnSpawn = false
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling

local parentOk = pcall(function()
    if gethui then
        gui.Parent = gethui()
    else
        gui.Parent = CoreGui
    end
end)
if not parentOk then
    gui.Parent = player:WaitForChild("PlayerGui")
end

local frame = Instance.new("Frame")
frame.Name = "Panel"
frame.Size = UDim2.fromOffset(270, 150)
frame.Position = UDim2.new(0, 18, 0.5, -75)
frame.BackgroundColor3 = Color3.fromRGB(22, 24, 30)
frame.BorderSizePixel = 0
frame.Parent = gui

local corner = Instance.new("UICorner")
corner.CornerRadius = UDim.new(0, 10)
corner.Parent = frame

local title = Instance.new("TextLabel")
title.Size = UDim2.new(1, -16, 0, 28)
title.Position = UDim2.fromOffset(8, 5)
title.BackgroundTransparency = 1
title.Text = "PC MOVEMENT • DIAGNOSTICO"
title.TextColor3 = Color3.fromRGB(245, 245, 245)
title.Font = Enum.Font.GothamBold
title.TextSize = 12
title.Parent = frame

local status = Instance.new("TextLabel")
status.Size = UDim2.new(1, -16, 0, 28)
status.Position = UDim2.fromOffset(8, 37)
status.BackgroundTransparency = 1
status.Text = "Pronto. Inicie antes dos testes."
status.TextColor3 = Color3.fromRGB(190, 198, 210)
status.Font = Enum.Font.Gotham
status.TextSize = 10
status.TextWrapped = true
status.Parent = frame

local function makeButton(text, x, callback, color)
    local button = Instance.new("TextButton")
    button.Size = UDim2.fromOffset(78, 34)
    button.Position = UDim2.fromOffset(x, 78)
    button.BackgroundColor3 = color
    button.BorderSizePixel = 0
    button.Text = text
    button.TextColor3 = Color3.new(1, 1, 1)
    button.Font = Enum.Font.GothamBold
    button.TextSize = 11
    button.Parent = frame
    local c = Instance.new("UICorner")
    c.CornerRadius = UDim.new(0, 7)
    c.Parent = button
    button.MouseButton1Click:Connect(callback)
    return button
end

makeButton("INICIAR", 8, function()
    if running then
        setStatus(status, "Diagnostico ja esta rodando.")
        return
    end
    running = true
    startedAt = os.clock()
    elapsed = 0
    sampleAccumulator = 0
    lastYaw = nil
    lastSampleTime = nil
    unwrappedYaw = 0
    samples = {}
    setStatus(status, "Gravando. Teste A, D, emotes e viradas.")
end, Color3.fromRGB(35, 135, 90))

makeButton("PARAR", 96, function()
    if not running then
        setStatus(status, "Diagnostico ja esta parado.")
        return
    end
    running = false
    setStatus(status, "Parado. " .. #samples .. " amostras prontas para salvar.")
end, Color3.fromRGB(170, 105, 35))

makeButton("SALVAR JSON", 184, function()
    saveJson(status)
end, Color3.fromRGB(55, 105, 185))

local dragging, dragStart, startPos
title.InputBegan:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.Touch or input.UserInputType == Enum.UserInputType.MouseButton1 then
        dragging = true
        dragStart = input.Position
        startPos = frame.Position
        input.Changed:Connect(function()
            if input.UserInputState == Enum.UserInputState.End then dragging = false end
        end)
    end
end)
UserInputService.InputChanged:Connect(function(input)
    if dragging and (input.UserInputType == Enum.UserInputType.Touch or input.UserInputType == Enum.UserInputType.MouseMovement) then
        local delta = input.Position - dragStart
        frame.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X, startPos.Y.Scale, startPos.Y.Offset + delta.Y)
    end
end)

table.insert(connections, RunService.Heartbeat:Connect(function(dt)
    if not running then return end
    sampleAccumulator = sampleAccumulator + dt
    if sampleAccumulator >= SAMPLE_INTERVAL then
        sampleAccumulator = sampleAccumulator % SAMPLE_INTERVAL
        takeSample()
        setStatus(status, "GRAVANDO • " .. #samples .. " amostras")
    end
end))

table.insert(connections, player.CharacterAdded:Connect(function()
    lastYaw = nil
    lastSampleTime = nil
end))

gui.Destroying:Connect(function()
    running = false
    for _, connection in ipairs(connections) do
        pcall(function() connection:Disconnect() end)
    end
end)

setStatus(status, "Pronto. Inicie antes dos testes.")
