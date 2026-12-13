--[[
    Blade Ball - PulseUI Combat Hub v2.0 (Safe External Engine)
    Library: https://raw.githubusercontent.com/sd-community1/PulseUI-library/refs/heads/main/PulseUI.lua
]]

-- ============================================================================
-- 0. SERVICES & CLEANUP REGISTRY
-- ============================================================================
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")
local Stats = game:GetService("Stats")
local CoreGui = game:GetService("CoreGui")

local VirtualInputManager = nil
pcall(function()
	VirtualInputManager = game:GetService("VirtualInputManager")
end)

local LocalPlayer = Players.LocalPlayer

if getgenv and getgenv().PULSEUI_BB_V2_CLEANUP then
	pcall(getgenv().PULSEUI_BB_V2_CLEANUP)
end

local State = {
	Unloaded = false,
	Master = true,

	-- Auto Parry
	AutoParry = false,
	ParryMethod = "Hybrid", -- "Hybrid" | "InputOnly" | "RemoteOnly"
	ParryOffsetMs = 15,
	DetectionMode = "Closest", -- "Closest" | "TargetedOnly" | "First"
	ReactionWindow = 28,
	PingComp = true,
	HumanJitterMs = 8,
	AssistedFallback = true,

	-- Auto Spam
	AutoSpam = false,
	SpamIntervalMs = 95,
	SpamCondition = "NearBall", -- "NearBall" | "InCombat" | "Always"
	SpamMode = "Toggle", -- "Hold" | "Toggle" | "Burst"
	SpamNearDist = 30,
	BurstSize = 4,
	BurstLeft = 0,
	HoldFiring = false,
	ToggleFiring = false,
	SpamAccum = 0,

	-- Dribble
	Dribble = false,
	DribbleWindowMs = 230,
	DribbleMinSpeed = 35,
	TimingBar = true,

	-- Visuals
	Visuals = true,
	TrackBall = true,
	DirArrow = true,
	DistReadout = true,
	TargetInfo = true,
	IndicatorSize = 14,

	-- Settings
	PerfMode = false,
	ConfigName = "bladeball_v2",

	-- Live Telemetry
	PingMs = 60,
	LastParryClock = 0,
	NextCooldownSec = 0.16,
	LastParryResult = "Standby",
	ParryChain = 0,
	PrevBallPart = nil,
	PrevBallVel = Vector3.zero,
	AssistedCue = false,
}

local Connections = {}
local Drawings = {}
local Instances = {}

local function AddConn(c)
	if c then
		table.insert(Connections, c)
	end
	return c
end

local function AddDrawing(d)
	if d then
		table.insert(Drawings, d)
	end
	return d
end

local function AddInst(i)
	if i then
		table.insert(Instances, i)
	end
	return i
end

-- ============================================================================
-- 1. SAFE BALL & REMOTE RESOLVER (NO CONTROLLER TAMPERING)
-- ============================================================================
local GameTargets = {
	ParryRemote = nil,
	SwingRemote = nil,
	RemoteSummary = "Input Mode",
}

local function GetHRP()
	local char = LocalPlayer and LocalPlayer.Character
	if not char then
		return nil
	end
	return char:FindFirstChild("HumanoidRootPart") or char:FindFirstChildWhichIsA("BasePart")
end

local function UpdatePing()
	local ping = nil
	pcall(function()
		local net = Stats:FindFirstChild("Network")
		local srv = net and net:FindFirstChild("ServerStatsItem")
		local dp = srv and srv:FindFirstChild("Data Ping")
		if dp and type(dp.GetValue) == "function" then
			ping = dp:GetValue()
		end
	end)
	if not ping and LocalPlayer and type(LocalPlayer.GetNetworkPing) == "function" then
		pcall(function()
			ping = LocalPlayer:GetNetworkPing() * 1000
		end)
	end
	if type(ping) == "number" and ping >= 0 and ping < 5000 then
		State.PingMs = math.floor(ping + 0.5)
	end
	return State.PingMs
end

-- Safely extracts a BasePart from a BasePart, Model, or Folder (avoids Folder.CFrame errors)
local function ResolveBallPart(inst)
	if not inst or not inst.Parent then
		return nil
	end
	if inst:IsA("BasePart") then
		return inst
	end
	if inst:IsA("Model") then
		return inst.PrimaryPart or inst:FindFirstChild("Ball") or inst:FindFirstChildWhichIsA("BasePart", true)
	end
	if inst:IsA("Folder") then
		return inst:FindFirstChild("Ball") or inst:FindFirstChildWhichIsA("BasePart", true)
	end
	return nil
end

local function ResolveRemotes()
	local parryFound, swingFound = nil, nil
	pcall(function()
		for _, obj in ipairs(ReplicatedStorage:GetDescendants()) do
			if obj:IsA("RemoteEvent") or obj:IsA("RemoteFunction") then
				local lower = string.lower(obj.Name)
				if not parryFound and (string.find(lower, "parry") or string.find(lower, "deflect") or string.find(lower, "block")) then
					parryFound = obj
				elseif not swingFound and (string.find(lower, "swing") or string.find(lower, "slash") or string.find(lower, "hit")) then
					swingFound = obj
				end
			end
		end
	end)

	GameTargets.ParryRemote = parryFound
	GameTargets.SwingRemote = swingFound or parryFound
	if parryFound then
		GameTargets.RemoteSummary = "Hybrid (" .. parryFound.Name .. " + Input)"
	else
		GameTargets.RemoteSummary = "Input (VirtualInput F)"
	end
end

local function CollectActiveBalls()
	local parts = {}
	local seen = {}

	local function pushCandidate(inst)
		local p = ResolveBallPart(inst)
		if p and p.Parent and not seen[p] then
			seen[p] = true
			table.insert(parts, p)
		end
	end

	-- 1. Standard Balls folder
	local ballsFolder = workspace:FindFirstChild("Balls")
	if ballsFolder then
		for _, child in ipairs(ballsFolder:GetChildren()) do
			pushCandidate(child)
		end
	end

	-- 2. Runtime folder (safely unwrapping Folders/Models)
	local runtimeFolder = workspace:FindFirstChild("Runtime")
	if runtimeFolder then
		for _, child in ipairs(runtimeFolder:GetChildren()) do
			local n = string.lower(child.Name)
			local isBallLike = string.find(n, "ball")
				or child:GetAttribute("realBall") ~= nil
				or child:GetAttribute("target") ~= nil
				or child:GetAttribute("Target") ~= nil
				or child:GetAttribute("speed") ~= nil
			if isBallLike then
				pushCandidate(child)
			end
		end
	end

	-- 3. Fallback scan if none matched above
	if #parts == 0 then
		for _, desc in ipairs(workspace:GetDescendants()) do
			if desc:IsA("BasePart") and not seen[desc] then
				local n = string.lower(desc.Name)
				if string.find(n, "ball") and (desc:GetAttribute("realBall") ~= nil or desc:GetAttribute("target") ~= nil or desc.Shape == Enum.PartType.Ball) then
					seen[desc] = true
					table.insert(parts, desc)
				end
			end
		end
	end

	return parts
end

local function ReadBallTelemetry(part)
	if not part or not part.Parent then
		return nil
	end
	local hrp = GetHRP()
	if not hrp then
		return nil
	end

	local pos = part.Position
	local vel = part.AssemblyLinearVelocity
	local container = part.Parent

	local attrSpeed = part:GetAttribute("speed") or (container and container:GetAttribute("speed"))
	local speed = (type(attrSpeed) == "number" and attrSpeed > 0) and attrSpeed or vel.Magnitude

	local targetName = "None"
	local ownerName = "Unknown"
	local targetsMe = false

	local function checkTargetSource(obj)
		if not obj then
			return
		end
		local tAttr = obj:GetAttribute("target") or obj:GetAttribute("Target")
		if type(tAttr) == "string" and tAttr ~= "" then
			targetName = tAttr
			if tAttr == LocalPlayer.Name then
				targetsMe = true
			end
		elseif typeof(tAttr) == "Instance" then
			targetName = tAttr.Name
			if tAttr == LocalPlayer or (LocalPlayer.Character and tAttr:IsDescendantOf(LocalPlayer.Character)) then
				targetsMe = true
			end
		end

		local tVal = obj:FindFirstChild("Target") or obj:FindFirstChild("target")
		if tVal and tVal:IsA("ObjectValue") and tVal.Value then
			targetName = tVal.Value.Name
			if tVal.Value == LocalPlayer or (LocalPlayer.Character and tVal.Value:IsDescendantOf(LocalPlayer.Character)) then
				targetsMe = true
			end
		elseif tVal and tVal:IsA("StringValue") and tVal.Value ~= "" then
			targetName = tVal.Value
			if tVal.Value == LocalPlayer.Name then
				targetsMe = true
			end
		end

		local oAttr = obj:GetAttribute("owner") or obj:GetAttribute("Owner") or obj:GetAttribute("from")
		if type(oAttr) == "string" and oAttr ~= "" then
			ownerName = oAttr
		elseif typeof(oAttr) == "Instance" then
			ownerName = oAttr.Name
		end
	end

	checkTargetSource(part)
	if container and container ~= workspace and container.Name ~= "Balls" and container.Name ~= "Runtime" then
		checkTargetSource(container)
	end

	-- Also check if a Highlight is attached to character or ball indicating active target
	if not targetsMe and LocalPlayer.Character and LocalPlayer.Character:FindFirstChildWhichIsA("Highlight") then
		targetsMe = true
		if targetName == "None" then
			targetName = LocalPlayer.Name
		end
	end

	local delta = hrp.Position - pos
	local dist = delta.Magnitude
	local closing = (dist > 0.001 and vel.Magnitude > 0.01) and vel:Dot(delta.Unit) or 0
	local tti = (closing > 1) and (dist / closing) or ((speed > 1) and (dist / speed) or math.huge)

	return {
		Part = part,
		Position = pos,
		Velocity = vel,
		Speed = speed,
		ClosingSpeed = closing,
		Distance = dist,
		TimeToImpact = tti,
		Target = targetName,
		Owner = ownerName,
		TargetsMe = targetsMe,
	}
end

local function SelectBall()
	local parts = CollectActiveBalls()
	if #parts == 0 then
		return nil
	end

	if State.DetectionMode == "First" then
		return ReadBallTelemetry(parts[1])
	elseif State.DetectionMode == "TargetedOnly" then
		local best = nil
		for _, p in ipairs(parts) do
			local d = ReadBallTelemetry(p)
			if d and d.TargetsMe then
				if not best or d.Distance < best.Distance then
					best = d
				end
			end
		end
		return best
	else
		local best = nil
		for _, p in ipairs(parts) do
			local d = ReadBallTelemetry(p)
			if d and (not best or d.Distance < best.Distance) then
				best = d
			end
		end
		return best
	end
end

-- ============================================================================
-- 2. SAFE PARRY EXECUTION (INPUT + OPTIONAL REMOTE, HUMANIZED CADENCE)
-- ============================================================================
local function SendNaturalParryInput()
	if not VirtualInputManager then
		return false
	end
	local ok = pcall(function()
		VirtualInputManager:SendKeyEvent(true, Enum.KeyCode.F, false, game)
		task.defer(function()
			pcall(function()
				VirtualInputManager:SendKeyEvent(false, Enum.KeyCode.F, false, game)
			end)
		end)
	end)
	return ok
end

local function TriggerParryAction(kind)
	if not State.Master then
		return false
	end

	local executed = false
	local label = "Failed"

	if State.ParryMethod == "InputOnly" then
		executed = SendNaturalParryInput()
		label = executed and "Input (F)" or "Input Unavailable"
	elseif State.ParryMethod == "RemoteOnly" then
		local remote = (kind == "Swing") and GameTargets.SwingRemote or GameTargets.ParryRemote
		if remote then
			executed = pcall(function()
				if remote:IsA("RemoteEvent") then
					remote:FireServer()
				elseif remote:IsA("RemoteFunction") then
					remote:InvokeServer()
				end
			end)
			label = executed and ("Remote (" .. remote.Name .. ")") or "Remote Blocked"
		else
			label = "No Remote"
		end
	else
		-- Hybrid: natural input first, remote fallback if needed
		executed = SendNaturalParryInput()
		if executed then
			label = "Hybrid Input"
		else
			local remote = (kind == "Swing") and GameTargets.SwingRemote or GameTargets.ParryRemote
			if remote then
				executed = pcall(function()
					if remote:IsA("RemoteEvent") then
						remote:FireServer()
					elseif remote:IsA("RemoteFunction") then
						remote:InvokeServer()
					end
				end)
				label = executed and "Hybrid Remote" or "Blocked"
			end
		end
	end

	local jitterSec = (math.random(-State.HumanJitterMs, State.HumanJitterMs)) / 1000
	State.LastParryClock = os.clock()
	State.NextCooldownSec = math.max(0.11, 0.15 + jitterSec)
	State.LastParryResult = label
	return executed
end

-- ============================================================================
-- 3. VISUALS & TIMING BAR
-- ============================================================================
local ESP = {
	Circle = nil,
	Line = nil,
	WingA = nil,
	WingB = nil,
	Label = nil,
	BarGui = nil,
	BarFill = nil,
	BarText = nil,
	Accent = Color3.fromRGB(192, 38, 211),
}

local function InitESP()
	if type(Drawing) == "table" and type(Drawing.new) == "function" then
		local c = AddDrawing(Drawing.new("Circle"))
		c.Thickness = 2
		c.NumSides = 32
		c.Filled = false
		c.Visible = false

		local l = AddDrawing(Drawing.new("Line"))
		l.Thickness = 2.5
		l.Visible = false

		local wa = AddDrawing(Drawing.new("Line"))
		wa.Thickness = 2.5
		wa.Visible = false

		local wb = AddDrawing(Drawing.new("Line"))
		wb.Thickness = 2.5
		wb.Visible = false

		local tx = AddDrawing(Drawing.new("Text"))
		tx.Size = 14
		tx.Center = true
		tx.Outline = true
		tx.Visible = false

		ESP.Circle, ESP.Line, ESP.WingA, ESP.WingB, ESP.Label = c, l, wa, wb, tx
	end

	local sg = Instance.new("ScreenGui")
	sg.Name = "PulseUI_BB_TimingBar"
	sg.ResetOnSpawn = false
	sg.IgnoreGuiInset = true
	sg.DisplayOrder = 40
	local okGui = pcall(function()
		sg.Parent = CoreGui
	end)
	if not okGui and LocalPlayer then
		sg.Parent = LocalPlayer:WaitForChild("PlayerGui")
	end
	AddInst(sg)

	local bar = Instance.new("Frame")
	bar.Size = UDim2.fromOffset(250, 26)
	bar.Position = UDim2.new(0.5, -125, 0.8, 0)
	bar.BackgroundColor3 = Color3.fromRGB(12, 12, 12)
	bar.BorderSizePixel = 0
	bar.Visible = false
	bar.Parent = sg
	Instance.new("UICorner", bar).CornerRadius = UDim.new(0, 8)

	local fill = Instance.new("Frame")
	fill.Size = UDim2.fromScale(0, 1)
	fill.BackgroundColor3 = ESP.Accent
	fill.BorderSizePixel = 0
	fill.Parent = bar
	Instance.new("UICorner", fill).CornerRadius = UDim.new(0, 8)

	local lbl = Instance.new("TextLabel")
	lbl.Size = UDim2.fromScale(1, 1)
	lbl.BackgroundTransparency = 1
	lbl.Font = Enum.Font.GothamBold
	lbl.TextSize = 12
	lbl.TextColor3 = Color3.fromRGB(242, 242, 242)
	lbl.Text = "TIMING"
	lbl.Parent = bar

	ESP.BarGui, ESP.BarFill, ESP.BarText = bar, fill, lbl
end

local function HideESP()
	if ESP.Circle then ESP.Circle.Visible = false end
	if ESP.Line then ESP.Line.Visible = false end
	if ESP.WingA then ESP.WingA.Visible = false end
	if ESP.WingB then ESP.WingB.Visible = false end
	if ESP.Label then ESP.Label.Visible = false end
	if ESP.BarGui then ESP.BarGui.Visible = false end
end

local function RenderESP(ball)
	if not State.Master or not State.Visuals or not ball or not ball.Part then
		HideESP()
		return
	end

	local cam = workspace.CurrentCamera
	if not cam then
		HideESP()
		return
	end

	local sp, onScreen = cam:WorldToViewportPoint(ball.Position)
	if not onScreen or sp.Z <= 0 then
		HideESP()
		return
	end

	local root2D = Vector2.new(sp.X, sp.Y)
	local white = Color3.fromRGB(242, 242, 242)

	if ESP.Circle then
		ESP.Circle.Visible = State.TrackBall
		if State.TrackBall then
			ESP.Circle.Position = root2D
			ESP.Circle.Radius = State.IndicatorSize
			ESP.Circle.Color = ball.TargetsMe and white or ESP.Accent
		end
	end

	if ESP.Line and ESP.WingA and ESP.WingB then
		local showArrow = State.DirArrow and (not State.PerfMode) and (ball.Velocity.Magnitude > 1)
		ESP.Line.Visible = showArrow
		ESP.WingA.Visible = showArrow
		ESP.WingB.Visible = showArrow
		if showArrow then
			local tipWorld = ball.Position + (ball.Velocity.Unit * 6)
			local tipSp, tipVis = cam:WorldToViewportPoint(tipWorld)
			if tipVis and tipSp.Z > 0 then
				local tip2D = Vector2.new(tipSp.X, tipSp.Y)
				local vec = tip2D - root2D
				if vec.Magnitude > 2 then
					local u = vec.Unit
					local n = Vector2.new(-u.Y, u.X)
					local base = tip2D - (u * 9)

					ESP.Line.From, ESP.Line.To, ESP.Line.Color = root2D, tip2D, ESP.Accent
					ESP.WingA.From, ESP.WingA.To, ESP.WingA.Color = tip2D, base + (n * 6), white
					ESP.WingB.From, ESP.WingB.To, ESP.WingB.Color = tip2D, base - (n * 6), white
				end
			end
		end
	end

	if ESP.Label then
		local showLbl = State.DistReadout or State.TargetInfo
		ESP.Label.Visible = showLbl
		if showLbl then
			local segs = {}
			if State.DistReadout then
				table.insert(segs, string.format("%.1f st", ball.Distance))
			end
			if State.TargetInfo then
				local ttiTxt = (ball.TimeToImpact < 10) and string.format("%.2fs", ball.TimeToImpact) or "--"
				table.insert(segs, string.format("T:%s | O:%s | %.0f u/s | TTI:%s", ball.Target, ball.Owner, ball.Speed, ttiTxt))
			end
			ESP.Label.Text = table.concat(segs, "  ")
			ESP.Label.Position = Vector2.new(root2D.X, root2D.Y + State.IndicatorSize + 6)
			ESP.Label.Color = white
		end
	end

	if ESP.BarGui and ESP.BarFill and ESP.BarText then
		local showBar = State.Dribble and State.TimingBar and (ball.Distance <= State.ReactionWindow * 1.6)
		ESP.BarGui.Visible = showBar
		if showBar then
			local pct = math.clamp(1 - (ball.Distance / math.max(1, State.ReactionWindow * 1.6)), 0, 1)
			ESP.BarFill.Size = UDim2.fromScale(pct, 1)
			ESP.BarFill.BackgroundColor3 = State.AssistedCue and white or ESP.Accent
			ESP.BarText.Text = State.AssistedCue
				and "PARRY WINDOW (ASSISTED)"
				or string.format("CHAIN %d | %.0f ST", State.ParryChain, ball.Distance)
		end
	end
end

-- ============================================================================
-- 4. COMBAT ENGINE STEPS (PARRY, SPAM, DRIBBLE)
-- ============================================================================
local function StepAutoParry(ball)
	State.AssistedCue = false
	if not State.Master or not State.AutoParry or not ball then
		return
	end

	if State.DetectionMode == "TargetedOnly" and not ball.TargetsMe then
		return
	end

	local pingSec = State.PingComp and (UpdatePing() / 1000) or 0
	local offsetSec = State.ParryOffsetMs / 1000
	local jitterSec = (math.random(-State.HumanJitterMs, State.HumanJitterMs)) / 1000
	local leadSec = math.max(0, pingSec + offsetSec + jitterSec)

	local inRange = ball.Distance <= State.ReactionWindow
	local approaching = ball.ClosingSpeed > 2

	if inRange and approaching and ball.TimeToImpact <= (0.28 + leadSec) then
		if (os.clock() - State.LastParryClock) >= State.NextCooldownSec then
			local ok = TriggerParryAction("Parry")
			if not ok and State.AssistedFallback then
				State.AssistedCue = true
				State.LastParryResult = "Assisted Cue"
			end
		end
	end
end

local function StepAutoSpam(dt, ball)
	if not State.Master or not State.AutoSpam then
		return
	end

	local condOk = false
	if State.SpamCondition == "Always" then
		condOk = true
	elseif State.SpamCondition == "InCombat" then
		condOk = (ball ~= nil) and (ball.TargetsMe or ball.Distance <= State.SpamNearDist)
	else
		condOk = (ball ~= nil) and (ball.Distance <= State.SpamNearDist)
	end

	local active = false
	if State.SpamMode == "Hold" then
		active = State.HoldFiring
	elseif State.SpamMode == "Toggle" then
		active = State.ToggleFiring
	elseif State.SpamMode == "Burst" then
		active = State.BurstLeft > 0
	end

	if not (condOk and active) then
		State.SpamAccum = 0
		return
	end

	local jitterSec = (math.random(-State.HumanJitterMs, State.HumanJitterMs)) / 1000
	local intervalSec = math.max(0.06, (State.SpamIntervalMs / 1000) + jitterSec)
	State.SpamAccum = State.SpamAccum + dt
	if State.SpamAccum >= intervalSec then
		State.SpamAccum = 0
		TriggerParryAction("Swing")
		if State.SpamMode == "Burst" and State.BurstLeft > 0 then
			State.BurstLeft = State.BurstLeft - 1
		end
	end
end

local function StepDribble(ball)
	if not ball then
		return
	end

	if State.PrevBallPart == ball.Part and State.PrevBallVel.Magnitude > State.DribbleMinSpeed and ball.Velocity.Magnitude > State.DribbleMinSpeed then
		local dot = State.PrevBallVel.Unit:Dot(ball.Velocity.Unit)
		if dot < -0.25 and ball.Distance <= (State.ReactionWindow * 1.4) then
			State.ParryChain = State.ParryChain + 1
		end
	end

	State.PrevBallPart = ball.Part
	State.PrevBallVel = ball.Velocity

	if State.Master and State.Dribble then
		local winSec = State.DribbleWindowMs / 1000
		if ball.ClosingSpeed > State.DribbleMinSpeed and ball.TimeToImpact <= winSec then
			if (os.clock() - State.LastParryClock) >= math.max(0.11, winSec * 0.5) then
				TriggerParryAction("Parry")
			end
		end
	end
end

-- ============================================================================
-- 5. PULSEUI v1.0.0 INTERFACE
-- ============================================================================
local function LoadPulseUI()
	if type(PulseUI) == "table" and type(PulseUI.CreateWindow) == "function" then
		return PulseUI
	end
	return loadstring(game:HttpGet("https://raw.githubusercontent.com/sd-community1/PulseUI-library/refs/heads/main/PulseUI.lua"))()
end

local function BuildHub()
	local Lib = LoadPulseUI()

	local Win = Lib.CreateWindow({
		Title = "PulseUI Blade Ball",
		Icon = "sword",
		Theme = "Obsidian",
		Folder = "PulseUI_BladeBall_V2",
		ToggleKey = Enum.KeyCode.RightShift,
		OnClose = function()
			if getgenv and getgenv().PULSEUI_BB_V2_CLEANUP then
				pcall(getgenv().PULSEUI_BB_V2_CLEANUP)
			end
		end,
	})

	-- MAIN TAB
	local MainTab = Win:AddTab("Main", "home")
	local MainLeft = MainTab:Section("Control & Safety", "Left")
	local MainRight = MainTab:Section("Live Game State", "Right")

	local infoPlayer = MainRight:Info("Player", LocalPlayer.Name)
	local infoPing = MainRight:Info("Ping", tostring(State.PingMs) .. " ms")
	local infoTarget = MainRight:Info("Ball Target", "None")
	local infoOwner = MainRight:Info("Ball Owner", "None")
	local infoParry = MainRight:Info("Last Action", State.LastParryResult)
	local infoSystems = MainRight:Info("Active Systems", "Standby")

	MainLeft:Toggle("Master Enable", State.Master, function(v)
		State.Master = v
		Win:Notify(v and "Master switch enabled" or "Master switch paused", 2.5, "info", "Main")
	end, "master_enable")

	MainLeft:Button("Panic (Kill All Active)", function()
		State.Master = false
		State.AutoParry = false
		State.AutoSpam = false
		State.Dribble = false
		State.Visuals = false
		State.ToggleFiring = false
		State.HoldFiring = false
		State.BurstLeft = 0
		HideESP()
		if Win.Flags.master_enable then Win.Flags.master_enable.set(false, true) end
		if Win.Flags.auto_parry then Win.Flags.auto_parry.set(false, true) end
		if Win.Flags.auto_spam then Win.Flags.auto_spam.set(false, true) end
		if Win.Flags.dribble_on then Win.Flags.dribble_on.set(false, true) end
		if Win.Flags.visuals_on then Win.Flags.visuals_on.set(false, true) end
		Win:Notify("All active features disabled", 3, "warning", "Panic")
	end, "siren", true)

	MainLeft:Paragraph("Safe External Mode | " .. GameTargets.RemoteSummary)

	-- AUTO PARRY TAB
	local ParryTab = Win:AddTab("Auto Parry", "shield")
	local ParryLeft = ParryTab:Section("Parry Engine", "Left")
	local ParryRight = ParryTab:Section("Timing & Humanizer", "Right")

	ParryLeft:Toggle("Auto Parry", State.AutoParry, function(v)
		State.AutoParry = v
	end, "auto_parry")

	ParryLeft:Dropdown("Execution Mode", { "Hybrid", "InputOnly", "RemoteOnly" }, State.ParryMethod, function(v)
		State.ParryMethod = v
	end, "parry_method")

	ParryLeft:Dropdown("Target Filter", { "Closest", "TargetedOnly", "First" }, State.DetectionMode, function(v)
		State.DetectionMode = v
	end, "detection_mode")

	ParryLeft:Toggle("Ping Compensation", State.PingComp, function(v)
		State.PingComp = v
	end, "ping_comp")

	ParryLeft:Toggle("Assisted Fallback", State.AssistedFallback, function(v)
		State.AssistedFallback = v
	end, "assisted_fallback")

	ParryRight:Slider("Timing Offset", -120, 150, State.ParryOffsetMs, function(v)
		State.ParryOffsetMs = v
	end, { step = 5, suffix = " ms" }, "parry_offset")

	ParryRight:Slider("Reaction Window", 8, 90, State.ReactionWindow, function(v)
		State.ReactionWindow = v
	end, { step = 1, suffix = " st" }, "reaction_window")

	ParryRight:Slider("Timing Jitter", 0, 25, State.HumanJitterMs, function(v)
		State.HumanJitterMs = v
	end, { step = 1, suffix = " ms" }, "human_jitter")

	local parryLastInfo = ParryRight:Info("Last Parry", "Never")

	-- AUTO SPAM TAB
	local SpamTab = Win:AddTab("Auto Spam", "zap")
	local SpamLeft = SpamTab:Section("Spam Controls", "Left")
	local SpamRight = SpamTab:Section("Trigger Conditions", "Right")

	SpamLeft:Toggle("Auto Spam", State.AutoSpam, function(v)
		State.AutoSpam = v
		if not v then
			State.ToggleFiring = false
			State.BurstLeft = 0
		end
	end, "auto_spam")

	SpamLeft:Dropdown("Spam Mode", { "Hold", "Toggle", "Burst" }, State.SpamMode, function(v)
		State.SpamMode = v
		if v == "Burst" then
			State.BurstLeft = State.BurstSize
		end
	end, "spam_mode")

	SpamLeft:Slider("Spam Interval", 60, 350, State.SpamIntervalMs, function(v)
		State.SpamIntervalMs = math.max(60, v)
	end, { step = 5, suffix = " ms" }, "spam_interval")

	SpamRight:Dropdown("Condition", { "NearBall", "InCombat", "Always" }, State.SpamCondition, function(v)
		State.SpamCondition = v
	end, "spam_condition")

	SpamRight:Slider("Near Distance", 10, 80, State.SpamNearDist, function(v)
		State.SpamNearDist = v
	end, { step = 1, suffix = " st" }, "spam_near_dist")

	SpamRight:Buttons({
		{
			"Fire Burst",
			function()
				State.BurstLeft = State.BurstSize
			end,
			"flame",
		},
		{
			"Toggle Active",
			function()
				State.ToggleFiring = not State.ToggleFiring
			end,
			"play",
		},
	})

	-- DRIBBLE TAB
	local DribbleTab = Win:AddTab("Dribble", "activity")
	local DribbleLeft = DribbleTab:Section("Dribble Assist", "Left")
	local DribbleRight = DribbleTab:Section("Window & Chain", "Right")

	DribbleLeft:Toggle("Dribble Assistant", State.Dribble, function(v)
		State.Dribble = v
		if not v and ESP.BarGui then
			ESP.BarGui.Visible = false
		end
	end, "dribble_on")

	DribbleLeft:Toggle("Timing Bar", State.TimingBar, function(v)
		State.TimingBar = v
		if not v and ESP.BarGui then
			ESP.BarGui.Visible = false
		end
	end, "timing_bar")

	DribbleLeft:Button("Reset Chain", function()
		State.ParryChain = 0
		Win:Notify("Chain counter reset to 0", 2, "info", "Dribble")
	end, "refresh-cw")

	DribbleRight:Slider("Dribble Window", 60, 600, State.DribbleWindowMs, function(v)
		State.DribbleWindowMs = v
	end, { step = 10, suffix = " ms" }, "dribble_window")

	DribbleRight:Slider("Min Ball Speed", 10, 220, State.DribbleMinSpeed, function(v)
		State.DribbleMinSpeed = v
	end, { step = 5, suffix = " u/s" }, "dribble_speed")

	local dribbleChainInfo = DribbleRight:Info("Chain Count", "0")

	-- VISUALS TAB
	local VisTab = Win:AddTab("Visuals", "eye")
	local VisLeft = VisTab:Section("Ball ESP", "Left")
	local VisRight = VisTab:Section("Readouts & Accent", "Right")

	VisLeft:Toggle("Enable Visuals", State.Visuals, function(v)
		State.Visuals = v
	end, "visuals_on")

	VisLeft:Toggle("Ball Tracker", State.TrackBall, function(v)
		State.TrackBall = v
	end, "track_ball")

	VisLeft:Toggle("Velocity Arrow", State.DirArrow, function(v)
		State.DirArrow = v
	end, "dir_arrow")

	VisRight:Toggle("Distance Readout", State.DistReadout, function(v)
		State.DistReadout = v
	end, "dist_readout")

	VisRight:Toggle("Target & TTI Info", State.TargetInfo, function(v)
		State.TargetInfo = v
	end, "target_info")

	VisRight:Slider("Tracker Size", 6, 32, State.IndicatorSize, function(v)
		State.IndicatorSize = v
	end, { step = 1, suffix = " px" }, "indicator_size")

	VisRight:ColorPicker("Accent Color", ESP.Accent, function(c)
		ESP.Accent = c
		if ESP.BarFill then
			ESP.BarFill.BackgroundColor3 = c
		end
		Win:SetColor("Accent", c)
	end, "accent_color")

	-- SETTINGS TAB
	local SettingsTab = Win:AddTab("Settings", "settings", true)
	local SetLeft = SettingsTab:Section("UI & Performance", "Left")
	local SetRight = SettingsTab:Section("Profile & Unload", "Right")

	SetLeft:Keybind("Toggle UI Key", Enum.KeyCode.RightShift, function(kc)
		Win.ToggleKey = kc
	end, "toggle_key")

	SetLeft:Toggle("Performance Mode", State.PerfMode, function(v)
		State.PerfMode = v
	end, "perf_mode")

	SetLeft:Slider("UI Scale", 75, 130, 100, function(v)
		Win:SetScale(v / 100)
	end, { step = 5, suffix = "%" }, "ui_scale")

	SetRight:TextBox("Profile Name", State.ConfigName, function(txt)
		if txt and txt ~= "" then
			State.ConfigName = txt
		end
	end)

	SetRight:Buttons({
		{
			"Save",
			function()
				local ok, err = Win:SaveConfig(State.ConfigName)
				Win:Notify(ok and ("Saved: " .. State.ConfigName) or ("Save failed: " .. tostring(err)), 3, ok and "info" or "warning", "Config")
			end,
			"save",
		},
		{
			"Load",
			function()
				local ok, err = Win:LoadConfig(State.ConfigName)
				Win:Notify(ok and ("Loaded: " .. State.ConfigName) or ("Load failed: " .. tostring(err)), 3, ok and "info" or "warning", "Config")
			end,
			"folder-open",
		},
	})

	SetRight:Button("Unload Hub", function()
		Win:RequestClose()
	end, "log-out", true)

	-- RUNTIME LOOPS
	local statsAccum = 0
	AddConn(RunService.Heartbeat:Connect(function(dt)
		if State.Unloaded then
			return
		end

		local ball = SelectBall()
		StepDribble(ball)
		StepAutoParry(ball)
		StepAutoSpam(dt, ball)

		local step = State.PerfMode and 0.25 or 0.10
		statsAccum = statsAccum + dt
		if statsAccum >= step then
			statsAccum = 0
			local ping = UpdatePing()
			infoPing:Set(tostring(ping) .. " ms")
			infoTarget:Set(ball and ball.Target or "None")
			infoOwner:Set(ball and ball.Owner or "None")
			infoParry:Set(State.LastParryResult)
			dribbleChainInfo:Set(tostring(State.ParryChain))

			local ago = (State.LastParryClock > 0) and string.format("%.1fs ago", os.clock() - State.LastParryClock) or "Never"
			parryLastInfo:Set(State.LastParryResult .. " (" .. ago .. ")")

			local active = {}
			if State.AutoParry then table.insert(active, "Parry") end
			if State.AutoSpam then table.insert(active, "Spam") end
			if State.Dribble then table.insert(active, "Dribble") end
			if State.Visuals then table.insert(active, "Visuals") end
			infoSystems:Set(#active > 0 and table.concat(active, ", ") or (State.Master and "Standby" or "Paused"))
		end
	end))

	local renderAccum = 0
	AddConn(RunService.RenderStepped:Connect(function(dt)
		if State.Unloaded then
			return
		end
		if State.PerfMode then
			renderAccum = renderAccum + dt
			if renderAccum < 0.033 then
				return
			end
			renderAccum = 0
		end
		RenderESP(SelectBall())
	end))

	AddConn(UserInputService.InputBegan:Connect(function(input, processed)
		if State.Unloaded or processed then
			return
		end
		if State.AutoSpam and State.SpamMode == "Hold" and input.KeyCode == Enum.KeyCode.E then
			State.HoldFiring = true
		elseif State.AutoSpam and State.SpamMode == "Toggle" and input.KeyCode == Enum.KeyCode.F then
			State.ToggleFiring = not State.ToggleFiring
		end
	end))

	AddConn(UserInputService.InputEnded:Connect(function(input)
		if State.Unloaded then
			return
		end
		if input.KeyCode == Enum.KeyCode.E then
			State.HoldFiring = false
		end
	end))

	AddConn(LocalPlayer.CharacterAdded:Connect(function()
		State.PrevBallPart = nil
		State.PrevBallVel = Vector3.zero
		State.HoldFiring = false
		State.BurstLeft = 0
	end))

	Win:Notify("Blade Ball v2 loaded (" .. GameTargets.RemoteSummary .. ")", 3, "info", "PulseUI")
	return Win
end

-- ============================================================================
-- 6. CLEANUP & INITIALIZATION
-- ============================================================================
local BuiltWindow = nil

local function CleanupAll()
	if State.Unloaded then
		return
	end
	State.Unloaded = true
	State.Master = false
	State.AutoParry = false
	State.AutoSpam = false
	State.Dribble = false
	State.Visuals = false

	for i = #Connections, 1, -1 do
		local c = Connections[i]
		Connections[i] = nil
		pcall(function()
			c:Disconnect()
		end)
	end

	HideESP()

	for i = #Drawings, 1, -1 do
		local d = Drawings[i]
		Drawings[i] = nil
		pcall(function()
			if d.Remove then d:Remove() elseif d.Destroy then d:Destroy() end
		end)
	end

	for i = #Instances, 1, -1 do
		local inst = Instances[i]
		Instances[i] = nil
		pcall(function()
			inst:Destroy()
		end)
	end

	if BuiltWindow then
		pcall(function()
			BuiltWindow:Destroy()
		end)
		BuiltWindow = nil
	end

	if getgenv then
		getgenv().PULSEUI_BB_V2_CLEANUP = nil
	end
end

if getgenv then
	getgenv().PULSEUI_BB_V2_CLEANUP = CleanupAll
end

ResolveRemotes()
InitESP()
BuiltWindow = BuildHub()
