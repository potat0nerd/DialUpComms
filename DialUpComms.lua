local MAJOR = 'DialUpComms';
local MINOR = 16;

---@alias DialUpComms.CallbackArgument string|number|boolean|table|function|nil

---@class DialUpComms.Limit
---@field budget number
---@field reset number

---@class DialUpComms.ChannelLimits
---@field total DialUpComms.Limit
---@field prefix DialUpComms.Limit?
---@field messageLength number

---ring buffer of timestamps
---@class DialUpComms.Cooldowns
---@field index number
---@field [number] number

---@class DialUpComms.QueuedMessage
---@field prefix string
---@field message string
---@field channel string
---@field target string?
---@field callbackFunction function?
---@field callbackArgument DialUpComms.CallbackArgument
---@field bytesSent number?
---@field totalAmountOfBytesToSend number?
---@field attempts number?

---@class DialUpComms.Queue
---@field first number
---@field last number
---@field [number] DialUpComms.QueuedMessage

---@class DialUpComms.IncomingPackage
---@field parts number
---@field prefix string
---@field id string
---@field startTime number
---@field sender string
---@field channel string
---@field partTable table<number, string>
---@field key string
---@field retriesLeft number
---@field lastPartTime number?
---@field requestedPart number?
---@field retryTicker FunctionContainer?

---@class DialUpComms.OutgoingPackage
---@field id string
---@field partTable table<number, string>
---@field target string?
---@field channel string
---@field prefix string
---@field sentParts number
---@field confirmedReceivers table<string, number>
---@field parts number
---@field statusCallback function?
---@field resendTimes table<number, number>?
---@field message string?
---@field priority string
---@field callbackFunction function?
---@field callbackArgument DialUpComms.CallbackArgument

---@class DialUpComms
---@field IncomingPackages table<string, DialUpComms.IncomingPackage>
---@field OutgoingPackages table<string, DialUpComms.OutgoingPackage>
---@field messageExpiry table<string, number>
---@field internallyRegisteredPrefixes table<string, function[]>
---@field NameToBnetGameID table<string, number>
---@field BnetGameIDToName table<string|number, string>
---@field Prefix string
---@field HeaderPrefix string
---@field ResponsePrefix string
---@field prefixCount number
---@field MessageIdLength number
---@field PartNumberMessageLength number
---@field Retries number
---@field RetryInterval number
---@field ResendCooldown number
---@field FailedSendDelay number
---@field LatencyBuffer number
---@field GlobalCommLimit DialUpComms.Limit
---@field ChatIsRestricted boolean
---@field CurrentRegion number
---@field debug boolean
---@field queueTypes string[]
---@field channelCooldowns table<string, DialUpComms.Cooldowns>
---@field retryTimes table<string, number>
---@field commLimits table<string, DialUpComms.ChannelLimits>
---@field sharedLimits table<string, string>
---@field queues table<string, table<string, DialUpComms.Queue>>
---@field queueTimer FunctionContainer?
---@field timers table<string, FunctionContainer>? From older embedded copies
---@field strchar table<number, string>
---@field strbyte table<string, number>
---@field PlayerNameFull string?
---@field CurrentRealm string?
---@field CommsAreHooked boolean?
---@field Eventframe Frame

---@type DialUpComms?, number?
local DialUpComms, oldMinor = LibStub:NewLibrary(MAJOR, MINOR);
if DialUpComms == nil then return; end;
DialUpComms.Prefix = 'DUC';

--these are nil on first load, but have to survive library upgrades
---@diagnostic disable: redundant-or
DialUpComms.IncomingPackages = DialUpComms.IncomingPackages or {};
DialUpComms.OutgoingPackages = DialUpComms.OutgoingPackages or {};
DialUpComms.messageExpiry = DialUpComms.messageExpiry or {};
DialUpComms.internallyRegisteredPrefixes = DialUpComms.internallyRegisteredPrefixes or {};
DialUpComms.NameToBnetGameID = DialUpComms.NameToBnetGameID or {};
DialUpComms.BnetGameIDToName = DialUpComms.BnetGameIDToName or {};
---@diagnostic enable: redundant-or

--Earlier embedded copies tracked outgoing messages without recording a sent count.
if oldMinor ~= nil and oldMinor < 14 then
    for _, package in pairs(DialUpComms.OutgoingPackages) do
        package.sentParts = package.parts;
    end;
end;

DialUpComms.queueTypes = {
    'URGENT',
    'ALERT',
    'NORMAL',
    'BULK',
    'LOWEST', --internal, acknowledgements of single part messages
};

DialUpComms.prefixCount = 0;
DialUpComms.channelCooldowns = {};
DialUpComms.retryTimes = {};

DialUpComms.MessageIdLength = 2;
DialUpComms.PartNumberMessageLength = 2;

DialUpComms.HeaderPrefix = 'DUC_HEADER';
DialUpComms.ResponsePrefix = 'DUC_RESPONSE';

DialUpComms.Retries = 5;
DialUpComms.RetryInterval = 120;

--multiple receivers tend to miss the same part, don't resend it for each one of them
DialUpComms.ResendCooldown = 5;

--pause a channel for this long after a failed send
DialUpComms.FailedSendDelay = 1;

--sometimes addon messages are throttled even though we're respecting the limits due to server lag
DialUpComms.LatencyBuffer = 0.01;

DialUpComms.GlobalCommLimit = {
    budget = 20,
    reset = 1,
};

DialUpComms.commLimits = {
    ['GUILD'] = {
        prefix = {
            budget = 10,
            reset = 10,
        },
        total = {
            budget = 20,
            reset = 2,
        },
        messageLength = 255,
    },
    ['WHISPER'] = {
        total = {
            budget = 20,
            reset = 1,
        },
        messageLength = 255,
    },
    ['BNET'] = {
        total = {
            budget = 3,
            reset = 3,
        },
        --capped at 4094, but takes prefix length into account
        messageLength = 4094 - (max(#DialUpComms.HeaderPrefix, #DialUpComms.Prefix)),
    },
    ['GROUP'] = {
        prefix = {
            budget = 10,
            reset = 10,
        },
        total = {
            budget = 20,
            reset = 1,
        },
        messageLength = 255,
    },
};

DialUpComms.sharedLimits = {
    ['INSTANCE_CHAT'] = 'GROUP',
    ['RAID'] = 'GROUP',
    ['PARTY'] = 'GROUP',
};

DialUpComms.ChatIsRestricted = false;
DialUpComms.CurrentRegion = GetCurrentRegion();

DialUpComms.debug = false;

local function debugPrint(...)
    if not DialUpComms.debug then return; end;
    print('|c' .. 'FF00d111' .. 'DialUpComms|r:', tostringall(...));
end;

--every addon message in the game goes through this lookup, so keep it a single table access
---@type table<string, 'HEADER'|'RESPONSE'|'PART'>
local prefixTypes = {};

local function registerPrefixes()
    C_ChatInfo.RegisterAddonMessagePrefix(DialUpComms.HeaderPrefix);
    C_ChatInfo.RegisterAddonMessagePrefix(DialUpComms.ResponsePrefix);
    prefixTypes[DialUpComms.HeaderPrefix] = 'HEADER';
    prefixTypes[DialUpComms.ResponsePrefix] = 'RESPONSE';
    local prefixesToRegister = 0;
    local highestBudget = 0;

    DialUpComms.channelCooldowns['GLOBAL'] = {index = 1,};

    for channel, channelLimits in pairs(DialUpComms.commLimits) do
        DialUpComms.channelCooldowns[channel] = {index = 1,};
        highestBudget = max(highestBudget, channelLimits.total.budget);
        if channelLimits.prefix ~= nil then
            local channelBudget = channelLimits.total.budget;
            local channelReset = channelLimits.total.reset;

            local prefixBudget = channelLimits.prefix.budget;
            local prefixReset = channelLimits.prefix.reset;
            local channelCommsPerSec = channelReset / channelBudget;
            local prefixCommsPerSec = prefixReset / prefixBudget;
            local additionalPrefixesRequired = math.ceil(prefixCommsPerSec / channelCommsPerSec);
            prefixesToRegister = prefixesToRegister + additionalPrefixesRequired;
        end;
    end;
    --prefixes are picked by cooldown index, so anything past the highest budget + 1 is never used. The client only allows a limited amount of prefixes
    prefixesToRegister = max(min(prefixesToRegister, highestBudget + 1), 1);
    for i = 1, prefixesToRegister do
        C_ChatInfo.RegisterAddonMessagePrefix(DialUpComms.Prefix .. i);
        C_ChatInfo.RegisterAddonMessagePrefix(DialUpComms.HeaderPrefix .. i);
        local result3 = C_ChatInfo.RegisterAddonMessagePrefix(DialUpComms.ResponsePrefix .. i);
        prefixTypes[DialUpComms.Prefix .. i] = 'PART';
        prefixTypes[DialUpComms.HeaderPrefix .. i] = 'HEADER';
        prefixTypes[DialUpComms.ResponsePrefix .. i] = 'RESPONSE';
        if result3 == Enum.RegisterAddonMessagePrefixResult.MaxPrefixes then
            debugPrint('Bailed early when registering prefixes', i - 1, prefixesToRegister);
            prefixesToRegister = max(i - 1, 1);
            break;
        end;
    end;
    DialUpComms.prefixCount = prefixesToRegister;
    debugPrint('Registered', prefixesToRegister, 'prefixes');
    local prefixLength = #tostring(prefixesToRegister);
    DialUpComms.commLimits.BNET.messageLength = DialUpComms.commLimits.BNET.messageLength - prefixLength;
end;

---@param prefix string?
---@param channel string?
---@param response number?
---@param message string?
function DialUpComms.OnMessageSent(prefix, channel, response, message)
    if response ~= nil and response ~= Enum.SendAddonMessageResult.Success then return; end;
    channel = channel and string.upper(channel) or 'GROUP';
    local limitType = DialUpComms.sharedLimits[channel] or channel;
    local cdTable = DialUpComms.channelCooldowns[limitType];
    local limits = DialUpComms.commLimits[limitType];
    if cdTable == nil or limits == nil then
        debugPrint('No comm limits found for', channel);
        return;
    end;
    local now = GetTime();
    cdTable[cdTable.index] = now;
    cdTable.index = cdTable.index + 1;
    if cdTable.index > limits.total.budget then cdTable.index = 1; end;

    local globalCDTable = DialUpComms.channelCooldowns['GLOBAL'];
    local globalIndex = globalCDTable.index;
    globalCDTable[globalIndex] = now;
    globalCDTable.index = globalIndex + 1;
    if globalCDTable.index > DialUpComms.GlobalCommLimit.budget then globalCDTable.index = 1; end;
end;

function DialUpComms.HookAddonMessages()
    --softhooking instead of hardhook comes with the disadvantage of not knowing the return value of a given message. depending on how blizzard handles the throttle this might not matter though
    --[[
    local oSendAddonMessage = C_ChatInfo.SendAddonMessage;
    local oSendAddonMessageLogged = C_ChatInfo.SendAddonMessageLogged;
    local oSendGameData = C_BattleNet.SendGameData;
    function C_ChatInfo.SendAddonMessage(prefix, message, channel, target)
        local response = oSendAddonMessage(prefix, message, channel, target);
        DialUpComms.OnMessageSent(prefix, channel, response, message);
        return response;
    end;

    function C_ChatInfo.SendAddonMessageLogged(prefix, message, channel, target)
        local response = oSendAddonMessageLogged(prefix, message, channel, target);
        DialUpComms.OnMessageSent(prefix, channel, response, message);
        return response;
    end;

    function C_BattleNet.SendGameData(gameAccountID, prefix, data)
        local response = oSendGameData(gameAccountID, prefix, data);
        DialUpComms.OnMessageSent(prefix, 'BNET', response, data);
        return response;
    end;
    ]]
    --

    if DialUpComms.CommsAreHooked ~= true then
        ---@param prefix string
        ---@param message string
        ---@param channel string?
        hooksecurefunc(_G.C_ChatInfo, 'SendAddonMessage', function(prefix, message, channel)
            DialUpComms.OnMessageSent(prefix, channel, nil, message);
        end);

        ---@param prefix string
        ---@param message string
        ---@param channel string?
        hooksecurefunc(_G.C_ChatInfo, 'SendAddonMessageLogged', function(prefix, message, channel)
            DialUpComms.OnMessageSent(prefix, channel, nil, message);
        end);
        ---@param _ number
        ---@param prefix string
        ---@param data string
        hooksecurefunc(_G.C_BattleNet, 'SendGameData', function(_, prefix, data)
            DialUpComms.OnMessageSent(prefix, 'BNET', nil, data);
        end);
    end;

    --it's possible that messages were sent by other addons pre hook, fill CD table to account for the worst case scenario
    for channel, info in pairs(DialUpComms.commLimits) do
        local budget = info.total.budget;

        for i = 1, budget do
            DialUpComms.OnMessageSent(nil, channel, nil, nil);
        end;
    end;

    debugPrint('CommsAreHooked: DUC version:', MINOR);
    DialUpComms.CommsAreHooked = true;
end;

---@param message string
---@param channel string
---@param target string?
---@return boolean
function DialUpComms.doesMessageExistInQueue(message, channel, target)
    channel = DialUpComms.sharedLimits[channel] or channel;
    for _, queueTable in pairs(DialUpComms.queues) do
        local queue = queueTable[channel];
        for i = queue.first, queue.last do
            local queuedMessageInfo = queue[i];
            if target == nil or target == queuedMessageInfo.target then
                if message == queuedMessageInfo.message then return true; end;
            end;
        end;
    end;
    return false;
end;

--The event fires during Activating, before InChatMessagingLockdown() turns true.
--There is no second event when the restriction becomes Active.
---@return boolean
local function isChatRestricted()
    return C_RestrictedActions.GetAddOnRestrictionState(Enum.AddOnRestrictionType.Chat) ~= Enum.AddOnRestrictionState.Inactive;
end;

function DialUpComms.OnLogin()
    --The realm may be unavailable until PLAYER_ENTERING_WORLD.
    local realm = GetNormalizedRealmName();
    local playerName = GetUnitName('player', true);
    if realm == nil or playerName == nil then return; end;
    DialUpComms.Eventframe:UnregisterEvent('PLAYER_ENTERING_WORLD');
    DialUpComms.CurrentRealm = realm;
    DialUpComms.PlayerNameFull = string.format('%s-%s', playerName, realm);

    --don't hook until we've ensured that we're up to date
    DialUpComms.ChatIsRestricted = isChatRestricted();
    DialUpComms.HookAddonMessages();

    DialUpComms.UpdateQueueState();
end;

--Short names refer to the local realm. Use the same identity for Battle.net and whisper replies.
---@param name string
---@return string
local function characterKey(name)
    if string.find(name, '-', 1, true) == nil then
        name = name .. '-' .. (DialUpComms.CurrentRealm or '');
    end;
    local normalized = string.gsub(name, '%s', '');
    return string.lower(normalized);
end;

--A single timer also covers late replies to messages whose payload we no longer need.
local function expireMessages()
    local now = GetTime();
    local allowed = DialUpComms.AddonCommsCurrentlyAllowed();
    for id, expires in pairs(DialUpComms.messageExpiry) do
        if expires <= now and (allowed or DialUpComms.OutgoingPackages[id] == nil) then
            DialUpComms.DropPackage(id);
            DialUpComms.messageExpiry[id] = nil;
        end;
    end;
    if next(DialUpComms.messageExpiry) ~= nil then C_Timer.After(DialUpComms.RetryInterval, expireMessages); end;
end;

---@param id string
local function refreshExpiry(id)
    if next(DialUpComms.messageExpiry) == nil then C_Timer.After(DialUpComms.RetryInterval, expireMessages); end;
    DialUpComms.messageExpiry[id] = GetTime() + DialUpComms.RetryInterval * (DialUpComms.Retries + 1);
end;

---@param self Frame
---@param event string
---@param prefix string
---@param message string
---@param channel string
---@param sender string
local function onEvent(self, event, prefix, message, channel, sender)
    if event == 'CHAT_MSG_ADDON' or event == 'BN_CHAT_MSG_ADDON' then
        local prefixType = prefixTypes[prefix];
        if prefixType == nil then return; end;
        if prefixType == 'HEADER' then
            local messageID = string.sub(message, 1, DialUpComms.MessageIdLength);
            local numParts = string.sub(message, DialUpComms.MessageIdLength + 1, DialUpComms.MessageIdLength + DialUpComms.PartNumberMessageLength);
            local prefixStart = DialUpComms.MessageIdLength + DialUpComms.PartNumberMessageLength + 1;
            local separator = string.find(message, ':', prefixStart, true);
            if separator == nil then --malformed
                return;
            end;
            local realPrefix = string.sub(message, prefixStart, separator - 1);
            if DialUpComms.internallyRegisteredPrefixes[realPrefix] == nil then return; end;
            local firstMessagePart = string.sub(message, DialUpComms.MessageIdLength + DialUpComms.PartNumberMessageLength + #realPrefix + 2, #message);
            if event == 'BN_CHAT_MSG_ADDON' then
                --need to provide name as it isn't available via C_BattleNet.GetGameAccountInfoByID when 'show as offline' is enabled
                local nameEnd = string.find(firstMessagePart, ':', 1, true);
                if nameEnd == nil then --malformed
                    return;
                end;
                local fullName = string.sub(firstMessagePart, 1, nameEnd - 1);
                DialUpComms.BnetGameIDToName[sender] = fullName;
                sender = fullName;
                firstMessagePart = string.sub(firstMessagePart, #sender + 2, #firstMessagePart);
            end;
            sender = Ambiguate(sender, 'none');
            DialUpComms.PrepIncomingPackage(realPrefix, DialUpComms:DecodeNumber(numParts), messageID, sender, channel);
            DialUpComms.AddNewPart(messageID, 1, firstMessagePart, sender);
        elseif prefixType == 'RESPONSE' then
            if #message ~= DialUpComms.MessageIdLength + DialUpComms.PartNumberMessageLength then return; end;
            if event == 'BN_CHAT_MSG_ADDON' then
                sender = DialUpComms.BnetGameIDToName[sender];
                if sender == nil then --we have not interacted with this person yet
                    return;
                end;
            end;
            local messageID = string.sub(message, 1, DialUpComms.MessageIdLength);
            local packetInfo = DialUpComms.OutgoingPackages[messageID];
            if packetInfo == nil or packetInfo.sentParts == 0 then return; end;
            local direct = packetInfo.channel == 'WHISPER' or packetInfo.channel == 'BNET';
            if direct and (packetInfo.target == nil or characterKey(sender) ~= characterKey(packetInfo.target)) then return; end;
            local numPartsCollected = DialUpComms:DecodeNumber(string.sub(message, DialUpComms.MessageIdLength + 1, DialUpComms.MessageIdLength + DialUpComms.PartNumberMessageLength));
            if numPartsCollected > packetInfo.sentParts then return; end;
            local previous = packetInfo.confirmedReceivers[sender];
            if previous ~= nil and previous > numPartsCollected then return; end;
            local now = GetTime();
            if packetInfo.sentParts == packetInfo.parts then refreshExpiry(messageID); end;
            packetInfo.confirmedReceivers[sender] = numPartsCollected;
            if packetInfo.statusCallback ~= nil then securecallfunction(packetInfo.statusCallback, packetInfo.confirmedReceivers, packetInfo.parts); end;
            local partsTotal = packetInfo.parts;
            if numPartsCollected > 0 and numPartsCollected < packetInfo.sentParts then
                local partToResend = numPartsCollected + 1;
                local messageToResend = packetInfo.partTable[partToResend];
                local resendTimes = packetInfo.resendTimes or {};
                packetInfo.resendTimes = resendTimes;
                local lastResend = resendTimes[partToResend];
                if lastResend ~= nil and now - lastResend < DialUpComms.ResendCooldown then return; end;
                if DialUpComms.doesMessageExistInQueue(messageToResend, packetInfo.channel, packetInfo.target) then return; end;
                resendTimes[partToResend] = now;
                DialUpComms:SendOrQueueMessage(DialUpComms.Prefix, messageToResend, packetInfo.channel, packetInfo.target, 'ALERT');
            end;
            --other channels have an unknown amount of receivers, those are cleared by the timeout instead
            if numPartsCollected ~= partsTotal or not direct then return; end;
            DialUpComms.DropPackage(messageID);
        else
            if event == 'BN_CHAT_MSG_ADDON' then
                sender = DialUpComms.BnetGameIDToName[sender];
                if sender == nil then --we have not interacted with this person yet
                    return;
                end;
            end;
            sender = Ambiguate(sender, 'none');
            local messageID = string.sub(message, 1, DialUpComms.MessageIdLength);
            local partNumber = string.sub(message, DialUpComms.MessageIdLength + 1, DialUpComms.MessageIdLength + DialUpComms.PartNumberMessageLength);
            local messagePart = string.sub(message, DialUpComms.MessageIdLength + DialUpComms.PartNumberMessageLength + 1, #message);
            DialUpComms.AddNewPart(messageID, DialUpComms:DecodeNumber(partNumber), messagePart, sender);
        end;
    elseif event == 'PLAYER_ENTERING_WORLD' then
        DialUpComms.OnLogin();
    elseif event == 'ADDON_RESTRICTION_STATE_CHANGED' then
        local newState = isChatRestricted();
        if DialUpComms.ChatIsRestricted == newState then return; end;
        DialUpComms.ChatIsRestricted = newState;
        debugPrint('Chat restriction changed', newState);
        DialUpComms.UpdateQueueState();
    else
        error('DComms BAD EVENT WEEWOO');
    end;
end;

--Responses use somebody else's ID. Remove just the matching side of the
--transfer and compact each affected queue once, preserving FIFO order.
---@param channel string
---@param id string
---@param target string?
---@param responses boolean
local function removeQueuedParts(channel, id, target, responses)
    local changed = false;
    for _, queueTable in pairs(DialUpComms.queues) do
        local queue = queueTable[channel];
        local write = queue.first;
        for i = queue.first, queue.last do
            local queued = queue[i];
            if (queued.prefix == DialUpComms.ResponsePrefix) == responses and queued.target == target
                and string.sub(queued.message, 1, DialUpComms.MessageIdLength) == id then
                changed = true;
            else
                if write ~= i then queue[write] = queued; end;
                write = write + 1;
            end;
        end;
        for i = write, queue.last do queue[i] = nil; end;
        queue.last = write - 1;
        if queue.last < queue.first then queue.first, queue.last = 1, 0; end;
    end;
    if changed then DialUpComms.ScheduleUpdate(); end;
end;

---@param packet DialUpComms.IncomingPackage
local function discardIncomingPackage(packet)
    if packet.retryTicker ~= nil then packet.retryTicker:Cancel(); end;
    DialUpComms.IncomingPackages[packet.key] = nil;
    removeQueuedParts('WHISPER', packet.id, packet.sender, true);
end;

---@param packet DialUpComms.IncomingPackage
function DialUpComms.SendResponsePacket(packet)
    if DialUpComms.UnitIsPlayer(packet.sender) then return; end;

    local channel = 'WHISPER';
    --if DialUpComms.CanSendToTargetViaBNET(packet.sender) then
    --channel = 'BNET';
    --end;
    local id = packet.id;
    local firstMissingPiece = DialUpComms.GetFirstMissingPiece(packet);

    local partsCollected = firstMissingPiece and firstMissingPiece - 1 or packet.parts;

    local prio = 'BULK';

    if packet.parts == 1 then
        prio = 'LOWEST'; --nothing is ever resent for these, so they can wait for everything else
    elseif partsCollected == 0 then
        prio = 'URGENT'; -- prio initial presponse in multi message situations
    end;

    local partsCollectedEncoded = DialUpComms:EncodeParts(partsCollected);
    local fullMessage = string.format('%s%s', id, partsCollectedEncoded);

    if DialUpComms.doesMessageExistInQueue(fullMessage, channel, packet.sender) then return; end;
    if packet.parts > 1 and partsCollected > 0 then removeQueuedParts('WHISPER', packet.id, packet.sender, true); end;
    DialUpComms:SendOrQueueMessage(DialUpComms.ResponsePrefix, fullMessage, channel, packet.sender, prio);
end;

---@param pack DialUpComms.IncomingPackage
---@return number?
function DialUpComms.GetFirstMissingPiece(pack)
    local partsTable = pack.partTable;
    for i = 1, pack.parts do
        if partsTable[i] == nil then return i; end;
    end;
end;

---@param ID string
---@param partNumber number
---@param message string
---@param sender string
function DialUpComms.AddNewPart(ID, partNumber, message, sender)
    local key = string.format('%s%s', sender, ID);
    local pack = DialUpComms.IncomingPackages[key];
    if pack == nil then return; end;
    if partNumber < 1 or partNumber > pack.parts then --malformed
        return;
    end;
    if pack.partTable[partNumber] ~= nil then --resent for someone else
        return;
    end;
    pack.partTable[partNumber] = message;
    pack.lastPartTime = GetTime();

    --'#' is unreliable while there are missing pieces
    if pack.partTable[pack.parts] == nil then
        if pack.requestedPart == partNumber then --transfer had stalled, keep going instead of waiting for the next retry
            pack.requestedPart = DialUpComms.GetFirstMissingPiece(pack);
            DialUpComms.SendResponsePacket(pack);
        end;
        return;
    end;
    local firstMissingPiece = DialUpComms.GetFirstMissingPiece(pack);
    if firstMissingPiece ~= nil then
        DialUpComms.SendResponsePacket(pack);
        return;
    end;
    DialUpComms.IncomingPackages[key] = nil;
    local fullMessage = table.concat(pack.partTable);
    if pack.retryTicker ~= nil then pack.retryTicker:Cancel(); end;
    DialUpComms.SendResponsePacket(pack);

    local callbacks = DialUpComms.internallyRegisteredPrefixes[pack.prefix];
    if callbacks == nil then return; end;
    for i = 1, #callbacks do
        securecallfunction(callbacks[i], pack.prefix, fullMessage, pack.channel, pack.sender);
    end;
    if pack.parts > 1 then debugPrint('Packet from', pack.sender, 'channel', pack.channel, 'completed. length:', #fullMessage); end;
end;

---@param prefix string
---@param parts number
---@param ID string
---@param sender string
---@param channel string
function DialUpComms.PrepIncomingPackage(prefix, parts, ID, sender, channel)
    if parts < 1 then --malformed
        return;
    end;
    ---@type DialUpComms.IncomingPackage
    local pack = {
        parts = parts,
        prefix = prefix,
        id = ID,
        startTime = GetTime(),
        sender = sender,
        channel = channel,
        partTable = {},
        key = string.format('%s%s', sender, ID),
        retriesLeft = DialUpComms.Retries,
    };
    local oldPack = DialUpComms.IncomingPackages[pack.key];
    if oldPack ~= nil then discardIncomingPackage(oldPack); end;
    DialUpComms.IncomingPackages[pack.key] = pack;
    if pack.parts == 1 then return; end;
    DialUpComms.SendResponsePacket(pack);
    pack.retryTicker = C_Timer.NewTicker(DialUpComms.RetryInterval, function()
        if not DialUpComms.AddonCommsCurrentlyAllowed() then return; end;
        if DialUpComms.GetFirstMissingPiece(pack) == nil then
            pack.retryTicker:Cancel();
            return;
        end;
        if pack.lastPartTime ~= nil and GetTime() - pack.lastPartTime < DialUpComms.RetryInterval then --still making progress
            pack.retriesLeft = DialUpComms.Retries;
            return;
        end;
        if pack.retriesLeft < 1 then
            discardIncomingPackage(pack);
            return;
        end;
        pack.retriesLeft = pack.retriesLeft - 1;
        pack.requestedPart = DialUpComms.GetFirstMissingPiece(pack);
        debugPrint('Requesting missing piece from', sender, 'channel', channel, 'retries left', pack.retriesLeft, 'packetID', ID);
        DialUpComms.SendResponsePacket(pack);
    end);
    debugPrint('Incoming multi part packet from', sender, 'channel', channel, 'parts', parts, 'prefix', prefix);
end;

---@param channel string
---@return number
function DialUpComms.getGlobalCDForChannel(channel)
    local limitType = DialUpComms.sharedLimits[channel] or channel;
    local cdTable = DialUpComms.channelCooldowns[limitType];
    local limits = DialUpComms.commLimits[limitType];
    if cdTable == nil or limits == nil then error('Invalid channel: ' .. channel); end;
    local totalIndex = cdTable.index;
    local totalCooldown = cdTable[totalIndex] or 0;
    local totalReset = limits.total.reset;
    return max(totalCooldown + totalReset + DialUpComms.LatencyBuffer, DialUpComms.retryTimes[limitType] or 0);
end;

---@return number
function DialUpComms.getGlobalCD()
    local cdTable = DialUpComms.channelCooldowns['GLOBAL'];
    local totalIndex = cdTable.index;
    local totalCooldown = cdTable[totalIndex] or 0;
    local totalReset = DialUpComms.GlobalCommLimit.reset;
    return totalCooldown + totalReset + DialUpComms.LatencyBuffer;
end;

---@param channel string
---@return boolean
function DialUpComms.canSendMessageInChannel(channel)
    if not DialUpComms.AddonCommsCurrentlyAllowed() then return false; end;
    local cd = DialUpComms.getGlobalCDForChannel(channel);
    local globalCD = DialUpComms.getGlobalCD();
    local now = GetTime();
    return cd <= now and globalCD <= now;
end;

---@param channel string
---@return number
function DialUpComms.getNextPrefixIndexForChannel(channel)
    local limitType = DialUpComms.sharedLimits[channel] or channel;
    local cdTable = DialUpComms.channelCooldowns[limitType];
    local index = cdTable.index;
    local count = DialUpComms.prefixCount;
    local prefixIndex = index % count + 1;
    return prefixIndex;
end;

function DialUpComms.init()
    DialUpComms.setupQueues();
    registerPrefixes();

    ---@diagnostic disable-next-line: redundant-or
    DialUpComms.Eventframe = DialUpComms.Eventframe or CreateFrame('Frame');
    DialUpComms.Eventframe:UnregisterAllEvents();
    DialUpComms.Eventframe:RegisterEvent('PLAYER_ENTERING_WORLD');
    DialUpComms.Eventframe:RegisterEvent('CHAT_MSG_ADDON');
    DialUpComms.Eventframe:RegisterEvent('BN_CHAT_MSG_ADDON');
    DialUpComms.Eventframe:RegisterEvent('ADDON_RESTRICTION_STATE_CHANGED');
    DialUpComms.Eventframe:SetScript('OnEvent', onEvent);
end;

---@param channel string
---@return number
function DialUpComms.getMaxMessageLengthForChannel(channel)
    local limits = DialUpComms.commLimits[DialUpComms.sharedLimits[channel] or channel];
    if limits == nil then error('Invalid channel: ' .. channel); end;
    return limits.messageLength;
end;

--the remaining parts are useless if one of them cannot be delivered
---@param messageID string
function DialUpComms.DropPackage(messageID)
    local package = DialUpComms.OutgoingPackages[messageID];
    if package == nil then return; end;
    DialUpComms.OutgoingPackages[messageID] = nil;
    if package.sentParts > 0 and DialUpComms.messageExpiry[messageID] == nil then refreshExpiry(messageID); end;
    if package.sentParts == package.parts and package.resendTimes == nil then return; end;

    local limitType = DialUpComms.sharedLimits[package.channel] or package.channel;
    removeQueuedParts(limitType, messageID, package.target, false);
end;

---@param prefix string
---@param message string
function DialUpComms.DropPackageOfMessage(prefix, message)
    if prefix == DialUpComms.ResponsePrefix then return; end;
    DialUpComms.DropPackage(string.sub(message, 1, DialUpComms.MessageIdLength));
end;

--bnet messages are formatted and split differently, so the whole package has to be rebuilt
---@param messageID string
function DialUpComms.FallbackToWhisper(messageID)
    local package = DialUpComms.OutgoingPackages[messageID];
    if package == nil or package.channel ~= 'BNET' or package.message == nil then return; end;
    DialUpComms.DropPackage(messageID);

    DialUpComms:SendCommMessage(package.prefix, package.message, 'WHISPER', package.target, package.priority, package.callbackFunction, package.callbackArgument, package.statusCallback);
end;

local fatalSendResults = {
    [Enum.SendAddonMessageResult.InvalidChatType] = 'InvalidChatType',
    [Enum.SendAddonMessageResult.InvalidChannel] = 'InvalidChannel',
    [Enum.SendAddonMessageResult.InvalidMessage] = 'InvalidMessage',
    [Enum.SendAddonMessageResult.InvalidPrefix] = 'InvalidPrefix',
    [Enum.SendAddonMessageResult.TargetRequired] = 'TargetRequired',
};

local throttledSendResults = {
    [Enum.SendAddonMessageResult.AddonMessageThrottle] = 'AddonMessageThrottle',
    [Enum.SendAddonMessageResult.ChannelThrottle] = 'ChannelThrottle',
};

---@param prefix string
---@param message string
local function recordSuccessfulSend(prefix, message)
    if prefix == DialUpComms.ResponsePrefix then return; end;
    local id = string.sub(message, 1, DialUpComms.MessageIdLength);
    local package = DialUpComms.OutgoingPackages[id];
    if package == nil then return; end;
    --Retransmissions must not advance the count of original parts sent.
    if package.partTable[package.sentParts + 1] == message then
        package.sentParts = package.sentParts + 1;
    end;
    if package.sentParts ~= package.parts then return; end;
    refreshExpiry(id);
    if package.parts == 1 and package.statusCallback == nil then
        DialUpComms.OutgoingPackages[id] = nil;
    end;
end;

---@param incomingPrefix string
---@param message string
---@param channel string
---@param target string?
---@param callbackFunction? function
---@param callbackArgument? DialUpComms.CallbackArgument
---@param bytesSent? number
---@param totalAmountOfBytesToSend? number
---@param attempts? number
function DialUpComms.SendMessageInternal(incomingPrefix, message, channel, target, callbackFunction, callbackArgument, bytesSent, totalAmountOfBytesToSend, attempts)
    local prefixIndex = DialUpComms.getNextPrefixIndexForChannel(channel);
    local prefix;
    if incomingPrefix == DialUpComms.HeaderPrefix or incomingPrefix == DialUpComms.ResponsePrefix then
        prefix = incomingPrefix .. prefixIndex;
    else
        prefix = DialUpComms.Prefix .. prefixIndex;
    end;
    debugPrint('Sending message with internal prefix', incomingPrefix, 'real prefix:', prefix, 'channel', channel, channel == 'WHISPER' and (target or '') or '');

    local response;
    if channel == 'BNET' then
        local gameId = target and DialUpComms.GetBNETGameIDForTarget(target);
        if gameId == nil then
            DialUpComms.FallbackToWhisper(string.sub(message, 1, DialUpComms.MessageIdLength));
            return;
        end;
        response = C_BattleNet.SendGameData(gameId, prefix, message);
    else
        response = C_ChatInfo.SendAddonMessage(prefix, message, channel, target);
    end;
    if response ~= Enum.SendAddonMessageResult.Success then
        debugPrint('Sending Comm FAILED. Response:', response, 'channel', channel, 'messageLength', #message, 'target', target, 'prefixLength', #prefix);

        --these should never happen
        local fatalError = fatalSendResults[response];
        if fatalError ~= nil then
            geterrorhandler()(string.format('DialUpComms: message dropped: %s (prefix %s, channel %s)', fatalError, prefix, channel));
            DialUpComms.DropPackageOfMessage(incomingPrefix, message);
            return;
        end;

        local throttleError = throttledSendResults[response];
        if throttleError ~= nil then
            geterrorhandler()(string.format('DialUpComms: message throttled, retrying: %s (prefix %s, channel %s)', throttleError, prefix, channel));
        elseif channel == 'BNET' and response ~= Enum.SendAddonMessageResult.AddOnMessageLockdown then --don't bother with bnet again
            DialUpComms.FallbackToWhisper(string.sub(message, 1, DialUpComms.MessageIdLength));
            return;
        end;
        if response == Enum.SendAddonMessageResult.TargetOffline or response == Enum.SendAddonMessageResult.NotInGroup or response == Enum.SendAddonMessageResult.NotInGuild then
            DialUpComms.DropPackageOfMessage(incomingPrefix, message);
            return;
        end;

        --throttles and lockdowns clear up on their own, anything else might be permanent
        if throttleError == nil and response ~= Enum.SendAddonMessageResult.AddOnMessageLockdown then
            attempts = (attempts or 0) + 1;
            if attempts > DialUpComms.Retries then
                geterrorhandler()(string.format('DialUpComms: message dropped after %d retries: response %s (prefix %s, channel %s)', DialUpComms.Retries, tostring(response), prefix, channel));
                DialUpComms.DropPackageOfMessage(incomingPrefix, message);
                return;
            end;
        end;

        debugPrint('Requeue message due to failure', incomingPrefix, channel, target or '');
        local limitType = DialUpComms.sharedLimits[channel] or channel;
        DialUpComms.retryTimes[limitType] = GetTime() + DialUpComms.FailedSendDelay;
        --goes to the front so that a header can't end up behind its own parts
        local queue = DialUpComms.queues.URGENT[limitType];
        queue.first = queue.first - 1;
        queue[queue.first] = {
            prefix = incomingPrefix,
            message = message,
            channel = channel,
            target = target,
            callbackFunction = callbackFunction,
            callbackArgument = callbackArgument,
            bytesSent = bytesSent,
            totalAmountOfBytesToSend = totalAmountOfBytesToSend,
            attempts = attempts,
        };
        return;
    end;
    recordSuccessfulSend(incomingPrefix, message);
    if callbackFunction ~= nil then securecallfunction(callbackFunction, callbackArgument, bytesSent, totalAmountOfBytesToSend); end;
end;

---@param queuedMessage DialUpComms.QueuedMessage
local function sendQueuedMessage(queuedMessage)
    DialUpComms.SendMessageInternal(
        queuedMessage.prefix,
        queuedMessage.message,
        queuedMessage.channel,
        queuedMessage.target,
        queuedMessage.callbackFunction,
        queuedMessage.callbackArgument,
        queuedMessage.bytesSent,
        queuedMessage.totalAmountOfBytesToSend,
        queuedMessage.attempts
    );
end;

local wakeAt = math.huge;
local running = false;

local function wake()
    DialUpComms.queueTimer = nil;
    wakeAt = math.huge;
    DialUpComms.UpdateQueueState();
end;

--All send queues share the earliest deadline. Idle or locked queues need no timer.
function DialUpComms.ScheduleUpdate()
    if running then return; end;
    local at = math.huge;
    if DialUpComms.AddonCommsCurrentlyAllowed() then
        local globalCD = DialUpComms.getGlobalCD();
        for channel in pairs(DialUpComms.commLimits) do
            if DialUpComms.hasQueuedMessages(channel) then
                at = min(at, max(globalCD, DialUpComms.getGlobalCDForChannel(channel)));
            end;
        end;
    end;
    if at == wakeAt then return; end;
    if DialUpComms.queueTimer ~= nil then DialUpComms.queueTimer:Cancel(); end;
    wakeAt = at;
    DialUpComms.queueTimer = nil;
    if at ~= math.huge then
        DialUpComms.queueTimer = C_Timer.NewTimer(max(0, at - GetTime()), wake);
    end;
end;

--Each shared limit gets one turn per round at each priority. A channel on
--cooldown must never hold up a ready channel, even at a lower priority.
local channels = {};
for channel in pairs(DialUpComms.commLimits) do channels[#channels + 1] = channel; end;
---@type table<string, number>
local lastChannel = {};

---@return DialUpComms.QueuedMessage?
local function popReadyMessage()
    local now = GetTime();
    if DialUpComms.getGlobalCD() > now then return nil; end;
    for _, priority in ipairs(DialUpComms.queueTypes) do
        local queues = DialUpComms.queues[priority];
        local start = lastChannel[priority] or 0;
        for offset = 1, #channels do
            local index = (start + offset - 1) % #channels + 1;
            local channel = channels[index];
            local queue = queues[channel];
            if queue.first <= queue.last and DialUpComms.getGlobalCDForChannel(channel) <= now then
                lastChannel[priority] = index;
                local message = queue[queue.first];
                queue[queue.first] = nil;
                queue.first = queue.first + 1;
                if queue.first > queue.last then queue.first, queue.last = 1, 0; end;
                return message;
            end;
        end;
    end;
end;

function DialUpComms.UpdateQueueState()
    --Sending can enqueue more work through callbacks, retries or Battle.net fallback.
    if running then return; end;
    running = true;
    while DialUpComms.AddonCommsCurrentlyAllowed() do
        local message = popReadyMessage();
        if message ~= nil then
            securecallfunction(sendQueuedMessage, message);
        else
            break;
        end;
    end;
    running = false;
    DialUpComms.ScheduleUpdate();
end;

---@param channel string
---@return boolean
function DialUpComms.hasQueuedMessages(channel)
    local limitType = DialUpComms.sharedLimits[channel] or channel;
    for _, queues in pairs(DialUpComms.queues) do
        local queue = queues[limitType];
        if queue ~= nil and queue.first <= queue.last then return true; end;
    end;
    return false;
end;

---@param prefix string
---@param message string
---@param channel string
---@param target string?
---@param priority string
---@param callbackFunction? function
---@param callbackArgument? DialUpComms.CallbackArgument
---@param bytesSent? number
---@param totalAmountOfBytesToSend? number
function DialUpComms:SendOrQueueMessage(prefix, message, channel, target, priority, callbackFunction, callbackArgument, bytesSent, totalAmountOfBytesToSend)
    local limitType = DialUpComms.sharedLimits[channel] or channel;
    local queues = DialUpComms.queues[priority];
    if queues == nil then error('Invalid priority: ' .. priority); end;
    local queue = queues[limitType];
    if queue == nil then error('Invalid channel: ' .. channel); end;
    queue.last = queue.last + 1;
    queue[queue.last] = {
        prefix = prefix,
        message = message,
        channel = channel,
        target = target,
        callbackFunction = callbackFunction,
        callbackArgument = callbackArgument,
        bytesSent = bytesSent,
        totalAmountOfBytesToSend = totalAmountOfBytesToSend,
    };
    --Appending behind an existing head cannot change the next wakeup.
    if running or queue.first ~= queue.last then return; end;
    if DialUpComms.canSendMessageInChannel(limitType) then
        DialUpComms.UpdateQueueState();
    else
        DialUpComms.ScheduleUpdate();
    end;
end;

---@param accountInfo BNetGameAccountInfo
---@param key string
---@return boolean
local function matchesCharacter(accountInfo, key)
    if accountInfo.regionID ~= DialUpComms.CurrentRegion then return false; end;
    if accountInfo.wowProjectID ~= nil and accountInfo.wowProjectID ~= WOW_PROJECT_ID then return false; end;
    local name, realm = accountInfo.characterName, accountInfo.realmName;
    if name == nil or name == '' or realm == nil or realm == '' then return false; end;
    return characterKey(name .. '-' .. realm) == key;
end;

---@param target string
---@param key string
---@return BNetGameAccountInfo?
local function getBNETInfoForTarget(target, key)
    local cachedID = DialUpComms.NameToBnetGameID[key];
    if cachedID ~= nil then
        local info = C_BattleNet.GetGameAccountInfoByID(cachedID);
        if info ~= nil and matchesCharacter(info, key) then return info; end;
        --Keep the last known ID when a friend appears offline, but discard a visible character switch.
        if info ~= nil and info.characterName ~= nil and info.characterName ~= '' then
            DialUpComms.NameToBnetGameID[key] = nil;
        end;
    end;

    local unitGUID = UnitGUID(target);
    if not issecretvalue(unitGUID) and unitGUID ~= nil then
        local info = C_BattleNet.GetGameAccountInfoByGUID(unitGUID);
        if info ~= nil and matchesCharacter(info, key) then
            DialUpComms.NameToBnetGameID[key] = info.gameAccountID;
            return info;
        end;
    end;

    for friendIndex = 1, BNGetNumFriends() do
        for accountIndex = 1, C_BattleNet.GetFriendNumGameAccounts(friendIndex) do
            local info = C_BattleNet.GetFriendGameAccountInfo(friendIndex, accountIndex);
            if info ~= nil and matchesCharacter(info, key) then
                DialUpComms.NameToBnetGameID[key] = info.gameAccountID;
                return info;
            end;
        end;
    end;
end;

---@param target string
---@return number?
function DialUpComms.GetBNETGameIDForTarget(target)
    local key = characterKey(target);
    local info = getBNETInfoForTarget(target, key);
    if info ~= nil then return info.gameAccountID; end;
    return DialUpComms.NameToBnetGameID[key];
end;

---@param target string
---@return boolean
--public API
---@diagnostic disable-next-line: unused-function
function DialUpComms.CanSendToTargetViaBNET(target)
    return getBNETInfoForTarget(target, characterKey(target)) ~= nil;
end;

---@param prefix string?
---@param message string?
---@param channel string?
---@param target string?
---@param priority string
---@param callbackFunction? function
---@param callbackArgument? DialUpComms.CallbackArgument
---@param statusCallback function?
---@return string?
function DialUpComms.IsMessageValid(prefix, message, channel, target, priority, callbackFunction, callbackArgument, statusCallback)
    if issecretvalue(message) then return 'Message is secret'; end;
    if prefix == nil then return 'Prefix missing'; end;
    if message == nil then return 'Message missing'; end;
    if channel == nil then return 'Channel missing'; end;
    if string.find(prefix, ':', 1, true) ~= nil then return 'Prefix cannot contain a colon'; end;
    if priority == 'LOWEST' or DialUpComms.queues[priority] == nil then return string.format('Invalid priority: %s', priority); end;

    --GROUP is only used internally, it's not an actual chat type
    if channel == 'GROUP' or (DialUpComms.commLimits[channel] == nil and DialUpComms.sharedLimits[channel] == nil) then return string.format('Invalid channel: %s', channel); end;

    if statusCallback ~= nil and type(statusCallback) ~= 'function' then return 'statusCallback is not a function'; end;

    if callbackFunction ~= nil and type(callbackFunction) ~= 'function' then return 'callbackFunction is not a function'; end;

    if channel == 'WHISPER' or channel == 'BNET' then
        if issecretvalue(target) then return string.format('%s target is secret', channel); end;
        if target == nil then return string.format('No %s target', channel); end;
    end;

    if channel == 'BNET' and DialUpComms.PlayerNameFull == nil then return 'BNET is not available until the player has logged in'; end;
end;

---@param prefix string
---@param message string
---@param channel "WHISPER"| "GUILD" | "BNET" | "INSTANCE_CHAT" | "RAID" | "PARTY"
---@param target string?
---@param priority "ALERT" | "NORMAL" | 'BULK' | nil
---@param callbackFunction function | nil
---@param callbackArgument? DialUpComms.CallbackArgument
---@param statusCallback function | nil
function DialUpComms:SendCommMessage(prefix, message, channel, target, priority, callbackFunction, callbackArgument, statusCallback)
    priority = priority and string.upper(priority) or 'NORMAL';
    channel = channel and string.upper(channel);
    --if channel == 'WHISPER' and DialUpComms.CanSendToTargetViaBNET(target) then
    --channel = 'BNET';
    --end;

    local errorMessage = DialUpComms.IsMessageValid(prefix, message, channel, target, priority, callbackFunction, callbackArgument, statusCallback);
    if errorMessage ~= nil then error(errorMessage); end;

    local messageID = DialUpComms.GenerateUniqueID();
    local fullMessage = message;
    local totalMessageLength = #message;
    local senderField = '';
    if channel == 'BNET' and DialUpComms.PlayerNameFull ~= nil then
        senderField = DialUpComms.PlayerNameFull .. ':';
    end;
    local headerLength = DialUpComms.MessageIdLength + DialUpComms.PartNumberMessageLength + #prefix + 1 + #senderField;
    local maxLength = DialUpComms.getMaxMessageLengthForChannel(channel);
    local spaceInHeader = maxLength - headerLength;

    if spaceInHeader < 0 then error('Prefix is too long'); end;

    local parts = 1;

    local partToSendWithHeader = string.sub(message, 1, spaceInHeader);
    local bytesSent = #partToSendWithHeader;

    message = string.sub(message, spaceInHeader + 1, #message);
    local messageLength = #message;
    parts = parts + math.ceil(messageLength / (maxLength - DialUpComms.MessageIdLength - DialUpComms.PartNumberMessageLength));

    local partsEncoded = DialUpComms:EncodeParts(parts);

    if #partsEncoded > DialUpComms.PartNumberMessageLength then error('Message is too long'); end;

    debugPrint('Outgoing message via prefix', prefix, 'length:', totalMessageLength, 'parts:', parts);

    local headerMessage = messageID .. partsEncoded .. prefix .. ':' .. senderField .. partToSendWithHeader;
    ---@type DialUpComms.OutgoingPackage
    local package = {
        id = messageID,
        partTable = {headerMessage,},
        target = target,
        channel = channel,
        prefix = prefix,
        sentParts = 0,
        confirmedReceivers = {},
        parts = parts,
        statusCallback = statusCallback,
        --needed to rebuild the package if bnet fails
        message = channel == 'BNET' and fullMessage or nil,
        priority = priority,
        callbackFunction = callbackFunction,
        callbackArgument = callbackArgument,
    };
    --Even single-part messages need a unique ID while they wait in the queue.
    DialUpComms.OutgoingPackages[messageID] = package;

    --FIFO within a priority keeps the header ahead of its parts without promoting bulk traffic.
    DialUpComms:SendOrQueueMessage(DialUpComms.HeaderPrefix, headerMessage, channel, target, priority, callbackFunction, callbackArgument, bytesSent, totalMessageLength);

    local cursor = 0;
    local textLengthPerMessage = maxLength - #messageID - #partsEncoded;
    for partNumber = 2, parts, 1 do
        if DialUpComms.OutgoingPackages[messageID] ~= package then --dropped or resent as whisper
            return;
        end;
        local encodedPartNumber = DialUpComms:EncodeParts(partNumber);

        local messagePart = string.sub(message, 1 + cursor, textLengthPerMessage + cursor);
        cursor = cursor + textLengthPerMessage;
        local messageToSend = string.format('%s%s%s', messageID, encodedPartNumber, messagePart);
        package.partTable[partNumber] = messageToSend;

        bytesSent = bytesSent + #messagePart;
        DialUpComms:SendOrQueueMessage(DialUpComms.Prefix, messageToSend, channel, target, priority, callbackFunction, callbackArgument, bytesSent, totalMessageLength);
    end;
end;

function DialUpComms.setupQueues()
    --Take over queued work from an older embedded copy.
    if DialUpComms.queueTimer ~= nil then
        DialUpComms.queueTimer:Cancel();
        DialUpComms.queueTimer = nil;
    end;
    if DialUpComms.timers ~= nil then
        for _, timer in pairs(DialUpComms.timers) do timer:Cancel(); end;
        DialUpComms.timers = nil;
    end;

    ---@diagnostic disable-next-line: redundant-or
    DialUpComms.queues = DialUpComms.queues or {};
    for _, priority in ipairs(DialUpComms.queueTypes) do
        local queues = DialUpComms.queues[priority] or {};
        DialUpComms.queues[priority] = queues;
        for _, channel in ipairs(channels) do
            local queue = queues[channel];
            if queue == nil then
                queues[channel] = {first = 1, last = 0};
            elseif oldMinor ~= nil and oldMinor < 15 then
                queue.first, queue.last = 1, #queue;
            end;
        end;
    end;
end;

---@param prefix string
---@param func function
--public API
---@diagnostic disable-next-line: unused-function
function DialUpComms:RegisterComm(prefix, func)
    DialUpComms.internallyRegisteredPrefixes[prefix] = DialUpComms.internallyRegisteredPrefixes[prefix] or {};
    table.insert(DialUpComms.internallyRegisteredPrefixes[prefix], func);
end;

---Remove all callbacks for a prefix, or all registrations of the given callback.
---@param prefix string
---@param func? function
---@return boolean removed
--public API
---@diagnostic disable-next-line: unused-function
function DialUpComms:UnregisterComm(prefix, func)
    local callbacks = DialUpComms.internallyRegisteredPrefixes[prefix];
    if callbacks == nil then return false; end;
    if func ~= nil then
        --A callback can unregister itself while AddNewPart is iterating this list.
        local remaining = {};
        for _, callback in ipairs(callbacks) do
            if callback ~= func then remaining[#remaining + 1] = callback; end;
        end;
        if #remaining == #callbacks then return false; end;
        if #remaining > 0 then
            DialUpComms.internallyRegisteredPrefixes[prefix] = remaining;
            return true;
        end;
    end;

    DialUpComms.internallyRegisteredPrefixes[prefix] = nil;
    for _, pack in pairs(DialUpComms.IncomingPackages) do
        if pack.prefix == prefix then discardIncomingPackage(pack); end;
    end;
    return true;
end;

DialUpComms.init();

DialUpComms.strchar = {};

--base254 because  string.char(0) and string.char(1) cannot be sent over chat channels
for i = 2, 255 do
    local symbol = string.char(i);
    DialUpComms.strchar[i - 2] = symbol;
end;
local zeroDigit = DialUpComms.strchar[0];

DialUpComms.strbyte = {};
for i, symbol in pairs(DialUpComms.strchar) do
    DialUpComms.strbyte[symbol] = i;
end;

---@param number string
---@return number
function DialUpComms:DecodeNumber(number)
    local result = 0;

    for i = 1, #number do
        local char = number:sub(i, i);
        local value = DialUpComms.strbyte[char];
        if value == nil then return 0; end; --malformed

        result = result * 254 + value;
    end;

    return result;
end;

---@param number number
---@return string
function DialUpComms:EncodeNumber(number)
    local ret = '';

    while number > 0 do
        local remainder = number % 254;
        local symbol = DialUpComms.strchar[remainder];
        ret = symbol .. ret;
        number = math.floor(number / 254);
    end;
    return ret;
end;

---@param number number
---@return string
function DialUpComms:EncodeParts(number)
    local encoded = DialUpComms:EncodeNumber(number);
    while #encoded < DialUpComms.PartNumberMessageLength do
        encoded = zeroDigit .. encoded;
    end;
    return encoded;
end;

---@return string
function DialUpComms.GenerateUniqueID()
    local count = 254 ^ DialUpComms.MessageIdLength;
    local start = math.random(0, count - 1);
    for offset = 0, count - 1 do
        local ret = DialUpComms:EncodeNumber((start + offset) % count);
        while #ret < DialUpComms.MessageIdLength do
            ret = zeroDigit .. ret;
        end;
        if DialUpComms.OutgoingPackages[ret] == nil and DialUpComms.messageExpiry[ret] == nil then return ret; end;
    end;
    error('DialUpComms: no free message IDs');
end;

---@return boolean
function DialUpComms.AddonCommsCurrentlyAllowed()
    return DialUpComms.CommsAreHooked == true and not DialUpComms.ChatIsRestricted;
end;

---@param name string
---@return boolean
function DialUpComms.UnitIsPlayer(name)
    name = Ambiguate(name, 'none');
    local result = UnitIsUnit(name, 'player');
    if issecretvalue(result) then return DialUpComms.PlayerNameFull ~= nil and name == Ambiguate(DialUpComms.PlayerNameFull, 'none'); end;
    return result == true;
end;

--loaded on demand or upgraded mid session, PLAYER_ENTERING_WORLD won't fire until the next loading screen
if IsLoggedIn() then DialUpComms.OnLogin(); end;
