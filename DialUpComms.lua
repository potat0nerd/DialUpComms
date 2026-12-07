local MAJOR = 'DialUpComms';
local MINOR = 12;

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
---@field startTime number
---@field confirmedReceivers table<string, number>
---@field parts number
---@field statusCallback function?
---@field lastActivity number?
---@field resendTimes table<number, number>?
---@field message string?
---@field priority string
---@field callbackFunction function?
---@field callbackArgument DialUpComms.CallbackArgument

---@class DialUpComms
---@field IncomingPackages table<string, DialUpComms.IncomingPackage>
---@field OutgoingPackages table<string, DialUpComms.OutgoingPackage>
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
---@field queues table<string, table<string, DialUpComms.QueuedMessage[]>>
---@field timers table<string, FunctionContainer?>
---@field strchar table<number, string>
---@field strbyte table<string, number>
---@field PlayerNameFull string?
---@field CurrentRealm string?
---@field CommsAreHooked boolean?
---@field Eventframe Frame

---@type DialUpComms?
local DialUpComms = LibStub:NewLibrary(MAJOR, MINOR);
if not DialUpComms then return; end;
DialUpComms.Prefix = 'DUC';

--these are nil on first load, but have to survive library upgrades
---@diagnostic disable: redundant-or
DialUpComms.IncomingPackages = DialUpComms.IncomingPackages or {};
DialUpComms.OutgoingPackages = DialUpComms.OutgoingPackages or {};
DialUpComms.internallyRegisteredPrefixes = DialUpComms.internallyRegisteredPrefixes or {};
DialUpComms.NameToBnetGameID = DialUpComms.NameToBnetGameID or {};
DialUpComms.BnetGameIDToName = DialUpComms.BnetGameIDToName or {};
---@diagnostic enable: redundant-or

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
        if channelLimits.prefix then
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
    if response and response ~= Enum.SendAddonMessageResult.Success then return; end;
    channel = channel and string.upper(channel) or 'GROUP';
    local limitType = DialUpComms.sharedLimits[channel] or channel;
    local cdTable = DialUpComms.channelCooldowns[limitType];
    if not cdTable then
        debugPrint('no cdtTable found for', channel);
        return;
    end;
    local now = GetTime();
    cdTable[cdTable.index] = now;
    cdTable.index = cdTable.index + 1;
    if cdTable.index > DialUpComms.commLimits[limitType].total.budget then cdTable.index = 1; end;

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

    if not DialUpComms.CommsAreHooked then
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
        for _, queuedMessageInfo in ipairs(queueTable[channel]) do
            if not target or target == queuedMessageInfo.target then
                if message == queuedMessageInfo.message then return true; end;
            end;
        end;
    end;
    return false;
end;

function DialUpComms.OnLogin()
    DialUpComms.Eventframe:UnregisterEvent('PLAYER_ENTERING_WORLD');
    DialUpComms.CurrentRealm = GetNormalizedRealmName(); --not available instantly on login
    DialUpComms.PlayerNameFull = string.format('%s-%s', GetUnitName('player', true), DialUpComms.CurrentRealm);

    --don't hook until we've ensured that we're up to date
    DialUpComms.ChatIsRestricted = C_ChatInfo.InChatMessagingLockdown();
    DialUpComms.HookAddonMessages();

    for queueType in pairs(DialUpComms.commLimits) do
        DialUpComms.UpdateQueueState(queueType);
    end;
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
        if not prefixType then return; end;
        if prefixType == 'HEADER' then
            local messageID = string.sub(message, 1, DialUpComms.MessageIdLength);
            local numParts = string.sub(message, DialUpComms.MessageIdLength + 1, DialUpComms.MessageIdLength + DialUpComms.PartNumberMessageLength);
            local prefixStart = DialUpComms.MessageIdLength + DialUpComms.PartNumberMessageLength + 1;
            local separator = string.find(message, ':', prefixStart, true);
            if not separator then --malformed
                return;
            end;
            local realPrefix = string.sub(message, prefixStart, separator - 1);
            if not DialUpComms.internallyRegisteredPrefixes[realPrefix] then return; end;
            local firstMessagePart = string.sub(message, DialUpComms.MessageIdLength + DialUpComms.PartNumberMessageLength + #realPrefix + 2, #message);
            if event == 'BN_CHAT_MSG_ADDON' then
                --need to provide name as it isn't available via C_BattleNet.GetGameAccountInfoByID when 'show as offline' is enabled
                local nameEnd = string.find(firstMessagePart, ':', 1, true);
                if not nameEnd then --malformed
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
            if event == 'BN_CHAT_MSG_ADDON' then
                sender = DialUpComms.BnetGameIDToName[sender];
                if not sender then --we have not interacted with this person yet
                    return;
                end;
            end;
            local messageID = string.sub(message, 1, DialUpComms.MessageIdLength);
            local packetInfo = DialUpComms.OutgoingPackages[messageID];
            if not packetInfo then return; end;
            local numPartsCollected = DialUpComms:DecodeNumber(string.sub(message, DialUpComms.MessageIdLength + 1, DialUpComms.MessageIdLength + DialUpComms.PartNumberMessageLength));
            local now = GetTime();
            packetInfo.lastActivity = now;
            packetInfo.confirmedReceivers[sender] = numPartsCollected;
            if packetInfo.statusCallback then securecallfunction(packetInfo.statusCallback, packetInfo.confirmedReceivers, packetInfo.parts); end;
            local partsTotal = packetInfo.parts;
            if
                numPartsCollected > 0 --initial response
            and numPartsCollected < partsTotal
            then
                local partToResend = numPartsCollected + 1;
                local messageToResend = packetInfo.partTable[partToResend];
                local resendTimes = packetInfo.resendTimes or {};
                packetInfo.resendTimes = resendTimes;
                local lastResend = resendTimes[partToResend];
                if lastResend and now - lastResend < DialUpComms.ResendCooldown then return; end;
                if DialUpComms.doesMessageExistInQueue(messageToResend, packetInfo.channel, packetInfo.target) then return; end;
                resendTimes[partToResend] = now;
                DialUpComms:SendOrQueueMessage(packetInfo.prefix, messageToResend, packetInfo.channel, packetInfo.target, 'ALERT');
            end;
            --other channels have an unknown amount of receivers, those are cleared by the timeout instead
            if numPartsCollected ~= partsTotal or (packetInfo.channel ~= 'WHISPER' and packetInfo.channel ~= 'BNET') then return; end;
            DialUpComms.OutgoingPackages[messageID] = nil;
        else
            if event == 'BN_CHAT_MSG_ADDON' then
                sender = DialUpComms.BnetGameIDToName[sender];
                if not sender then --we have not interacted with this person yet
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
        local newState = C_ChatInfo.InChatMessagingLockdown();
        if DialUpComms.ChatIsRestricted == newState then return; end;
        DialUpComms.ChatIsRestricted = newState;
        if DialUpComms.ChatIsRestricted then
            debugPrint('Chat restriction is now enforced');
            return;
        end;
        debugPrint('Chat restriction is now cleared');
        for queueType in pairs(DialUpComms.commLimits) do
            DialUpComms.UpdateQueueState(queueType);
        end;
    else
        error('DComms BAD EVENT WEEWOO');
    end;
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
    DialUpComms:SendOrQueueMessage(DialUpComms.ResponsePrefix, fullMessage, channel, packet.sender, prio);
end;

---@param pack DialUpComms.IncomingPackage
---@return number?
function DialUpComms.GetFirstMissingPiece(pack)
    local partsTable = pack.partTable;
    for i = 1, pack.parts do
        if not partsTable[i] then return i; end;
    end;
end;

---@param ID string
---@param partNumber number
---@param message string
---@param sender string
function DialUpComms.AddNewPart(ID, partNumber, message, sender)
    assert(sender);
    local key = string.format('%s%s', sender, ID);
    local pack = DialUpComms.IncomingPackages[key];
    if not pack then return; end;
    if partNumber < 1 or partNumber > pack.parts then --malformed
        return;
    end;
    if pack.partTable[partNumber] then --resent for someone else
        return;
    end;
    pack.partTable[partNumber] = message;
    pack.lastPartTime = GetTime();

    --'#' is unreliable while there are missing pieces
    if not pack.partTable[pack.parts] then
        if pack.requestedPart == partNumber then --transfer had stalled, keep going instead of waiting for the next retry
            pack.requestedPart = DialUpComms.GetFirstMissingPiece(pack);
            DialUpComms.SendResponsePacket(pack);
        end;
        return;
    end;
    local firstMissingPiece = DialUpComms.GetFirstMissingPiece(pack);
    if firstMissingPiece then
        DialUpComms.SendResponsePacket(pack);
        return;
    end;
    DialUpComms.IncomingPackages[key] = nil;
    local fullMessage = table.concat(pack.partTable);
    if pack.retryTicker then pack.retryTicker:Cancel(); end;
    DialUpComms.SendResponsePacket(pack);

    for _, func in ipairs(DialUpComms.internallyRegisteredPrefixes[pack.prefix]) do
        securecallfunction(func, pack.prefix, fullMessage, pack.channel, pack.sender);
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
    if oldPack and oldPack.retryTicker then oldPack.retryTicker:Cancel(); end;
    DialUpComms.IncomingPackages[pack.key] = pack;
    if pack.parts == 1 then return; end;
    DialUpComms.SendResponsePacket(pack);
    pack.retryTicker = C_Timer.NewTicker(DialUpComms.RetryInterval, function()
        if not DialUpComms.AddonCommsCurrentlyAllowed() then return; end;
        if not DialUpComms.GetFirstMissingPiece(pack) then
            pack.retryTicker:Cancel();
            return;
        end;
        if pack.lastPartTime and GetTime() - pack.lastPartTime < DialUpComms.RetryInterval then --still making progress
            pack.retriesLeft = DialUpComms.Retries;
            return;
        end;
        if pack.retriesLeft < 1 then
            pack.retryTicker:Cancel();
            DialUpComms.IncomingPackages[pack.key] = nil;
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
    local totalIndex = cdTable.index;
    local totalCooldown = cdTable[totalIndex] or 0;
    local totalReset = DialUpComms.commLimits[limitType].total.reset;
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
    return cd < now and globalCD < now;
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
    channel = DialUpComms.sharedLimits[channel] or channel;
    return DialUpComms.commLimits[channel].messageLength;
end;

--the remaining parts are useless if one of them cannot be delivered
---@param messageID string
function DialUpComms.DropPackage(messageID)
    local package = DialUpComms.OutgoingPackages[messageID];
    if not package then return; end;
    DialUpComms.OutgoingPackages[messageID] = nil;

    local limitType = DialUpComms.sharedLimits[package.channel] or package.channel;
    for _, queueTable in pairs(DialUpComms.queues) do
        local queue = queueTable[limitType];
        for i = #queue, 1, -1 do
            local queued = queue[i];
            --responses start with the id of somebody else's package
            if queued.prefix ~= DialUpComms.ResponsePrefix and queued.target == package.target and string.sub(queued.message, 1, DialUpComms.MessageIdLength) == messageID then table.remove(queue, i); end;
        end;
    end;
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
    if not package or package.channel ~= 'BNET' or not package.message then return; end;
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
    debugPrint('Sending message with internal prefix', incomingPrefix, 'real prefix:', prefix, 'channel', channel, channel == 'WHISPER' and target or '');

    local response;
    if channel == 'BNET' then
        local gameId = target and DialUpComms.GetBNETGameIDForTarget(target); -- tf do we do if gameId isn't available here
        if gameId then response = C_BattleNet.SendGameData(gameId, prefix, message); end;
    else
        response = C_ChatInfo.SendAddonMessage(prefix, message, channel, target);
    end;
    if response ~= Enum.SendAddonMessageResult.Success then
        debugPrint('Sending Comm FAILED. Response:', response, 'channel', channel, 'messageLength', #message, 'target', target, 'prefixLength', #prefix);

        --these should never happen
        local fatalError = fatalSendResults[response];
        if fatalError then
            geterrorhandler()(string.format('DialUpComms: message dropped: %s (prefix %s, channel %s)', fatalError, prefix, channel));
            DialUpComms.DropPackageOfMessage(incomingPrefix, message);
            return;
        end;

        local throttleError = throttledSendResults[response];
        if throttleError then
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
        if not throttleError and response ~= Enum.SendAddonMessageResult.AddOnMessageLockdown then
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
        table.insert(DialUpComms.queues.URGENT[limitType], 1, {
            prefix = incomingPrefix,
            message = message,
            channel = channel,
            target = target,
            callbackFunction = callbackFunction,
            callbackArgument = callbackArgument,
            bytesSent = bytesSent,
            totalAmountOfBytesToSend = totalAmountOfBytesToSend,
            attempts = attempts,
        });
        DialUpComms.ScheduleUpdate(limitType);
        return;
    end;
    if callbackFunction then securecallfunction(callbackFunction, callbackArgument, bytesSent, totalAmountOfBytesToSend); end;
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

---@param channel string
---@return DialUpComms.QueuedMessage?
local function popQueuedMessage(channel)
    for _, prio in ipairs(DialUpComms.queueTypes) do
        local queue = DialUpComms.queues[prio][channel];
        if queue[1] then return table.remove(queue, 1); end;
    end;
    return nil;
end;

---@param channel string
function DialUpComms.UpdateQueueState(channel)
    while DialUpComms.hasQueuedMessages(channel) do
        if not DialUpComms.canSendMessageInChannel(channel) then
            DialUpComms.ScheduleUpdate(channel);
            return;
        end;
        --remove before sending and route errors to the errorhandler so that a bad message can't stall the queue
        local queuedMessage = popQueuedMessage(channel);
        if queuedMessage then securecallfunction(sendQueuedMessage, queuedMessage); end;
    end;
end;

---@param channel string
function DialUpComms.ScheduleUpdate(channel)
    if not DialUpComms.AddonCommsCurrentlyAllowed() then
        debugPrint('Did not schedule update due to chat restriction', channel);
        return;
    end;
    if DialUpComms.timers[channel] then
        --debugPrint('Did not schedule update due to timer already existing. Channel', channel);
        return;
    end;

    local channelAvailableTime = math.max(DialUpComms.getGlobalCDForChannel(channel), DialUpComms.getGlobalCD());
    local now = GetTime();
    local timeUntilAvailable = math.max(channelAvailableTime - now, 0);
    DialUpComms.timers[channel] = C_Timer.NewTimer(timeUntilAvailable, function()
        DialUpComms.timers[channel] = nil;
        DialUpComms.UpdateQueueState(channel);
    end);
    debugPrint('Scheduled update happening in', timeUntilAvailable, 'seconds', 'channel', channel);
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
function DialUpComms:QueueMessage(prefix, message, channel, target, priority, callbackFunction, callbackArgument, bytesSent, totalAmountOfBytesToSend)
    local channelQueue = DialUpComms.sharedLimits[channel] or channel;
    local queue = DialUpComms.queues[priority][channelQueue];
    queue[#queue+1] = {
        prefix = prefix,
        message = message,
        channel = channel,
        target = target,
        callbackFunction = callbackFunction,
        callbackArgument = callbackArgument,
        bytesSent = bytesSent,
        totalAmountOfBytesToSend = totalAmountOfBytesToSend,
    };
    --debugPrint('Queueing message for prefix', prefix, 'prio', priority, 'channel', channel, '. Current queue length', #queue);
    DialUpComms.ScheduleUpdate(channelQueue);
end;

---@param channel string
---@return boolean
function DialUpComms.hasQueuedMessages(channel)
    local channelQueue = DialUpComms.sharedLimits[channel] or channel;
    for _, queueTable in pairs(DialUpComms.queues) do
        if queueTable[channelQueue][1] then return true; end;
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
    --don't let new messages skip ahead of queued ones
    if DialUpComms.hasQueuedMessages(channel) or not DialUpComms.canSendMessageInChannel(channel) then
        DialUpComms:QueueMessage(prefix, message, channel, target, priority, callbackFunction, callbackArgument, bytesSent, totalAmountOfBytesToSend);
        return;
    end;
    DialUpComms.SendMessageInternal(prefix, message, channel, target, callbackFunction, callbackArgument, bytesSent, totalAmountOfBytesToSend);
end;

---@param accountInfo BNetGameAccountInfo?
---@return string? name
---@return string? realm
local function getCharacterNameFromAccountInfo(accountInfo)
    if not accountInfo then return nil, nil; end;
    --regionID can be missing despite its annotation
    ---@diagnostic disable-next-line: redundant-condition
    if not accountInfo.regionID then return nil, nil; end;
    local matchesMyRegion = accountInfo.regionID == DialUpComms.CurrentRegion;
    if not matchesMyRegion then return nil, nil; end;
    --friends on classic can have the same name
    if accountInfo.wowProjectID and accountInfo.wowProjectID ~= WOW_PROJECT_ID then return nil, nil; end;
    local name = accountInfo.characterName;
    local realm = accountInfo.realmName;
    return name, realm;
end;

--the cached game account might be on a different character by now
---@param target string
local function clearStaleBNETCache(target)
    local gameID = DialUpComms.NameToBnetGameID[target];
    local accountInfo = gameID and C_BattleNet.GetGameAccountInfoByID(gameID);
    local name = accountInfo and accountInfo.characterName;
    --name isn't available if they appear offline, keep the cached id in that case
    if name and name ~= '' and name ~= string.match(target, '^[^-]+') then DialUpComms.NameToBnetGameID[target] = nil; end;
end;

---@param target string
---@return BNetGameAccountInfo?
local function getBNETInfoForTarget(target)
    clearStaleBNETCache(target);
    if DialUpComms.NameToBnetGameID[target] then
        local accountInfo = C_BattleNet.GetGameAccountInfoByID(DialUpComms.NameToBnetGameID[target]);

        if accountInfo then
            debugPrint('found bnetInfo for', target, 'via cached id');
            return accountInfo;
        end;
    end;
    local unitGUID = UnitGUID(target);
    if unitGUID and not issecretvalue(unitGUID) then
        local accountInfo = C_BattleNet.GetGameAccountInfoByGUID(unitGUID);

        if accountInfo then
            DialUpComms.NameToBnetGameID[target] = accountInfo.gameAccountID;
            debugPrint('found bnetInfo for', target, 'via GUID');
            return accountInfo;
        end;
    end;

    local myRealm = DialUpComms.CurrentRealm or '';
    for friendIndex = 1, BNGetNumFriends() do
        local accIndexes = C_BattleNet.GetFriendNumGameAccounts(friendIndex);
        for accountIndex = 1, accIndexes do
            local accountInfo = C_BattleNet.GetFriendGameAccountInfo(friendIndex, accountIndex);

            local name, realm = getCharacterNameFromAccountInfo(accountInfo);
            if accountInfo and name then
                --realmName can be missing despite its annotation
                ---@diagnostic disable-next-line: redundant-or
                local realmIncludedName = string.format('%s-%s', name, realm or myRealm);
                if target == realmIncludedName or target == name then
                    DialUpComms.NameToBnetGameID[realmIncludedName] = accountInfo.gameAccountID;
                    DialUpComms.NameToBnetGameID[name] = accountInfo.gameAccountID;
                    return accountInfo;
                end;
            end;
        end;
    end;
end;

---@param target string
---@return number?
function DialUpComms.GetBNETGameIDForTarget(target)
    clearStaleBNETCache(target);
    if DialUpComms.NameToBnetGameID[target] then return DialUpComms.NameToBnetGameID[target]; end;
    local accountInfo = getBNETInfoForTarget(target);
    if not accountInfo then return nil; end;
    return accountInfo.gameAccountID;
end;

--we cannot cache this one since we need to know if the receiver is online
---@param target string
---@return boolean
--public API
---@diagnostic disable-next-line: unused-function
function DialUpComms.CanSendToTargetViaBNET(target)
    return getBNETInfoForTarget(target) and true or false;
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
    if not prefix then return 'Prefix missing'; end;
    if not message then return 'Message missing'; end;
    if not channel then return 'Channel missing'; end;
    if string.find(prefix, ':', 1, true) then return 'Prefix cannot contain a colon'; end;
    if priority == 'LOWEST' or not DialUpComms.queues[priority] then return string.format('Invalid priority: %s', priority); end;

    --GROUP is only used internally, it's not an actual chat type
    if channel == 'GROUP' or (not DialUpComms.commLimits[channel] and not DialUpComms.sharedLimits[channel]) then return string.format('Invalid channel: %s', channel); end;

    if statusCallback and type(statusCallback) ~= 'function' then return 'statusCallback is not a function'; end;

    if callbackFunction and type(callbackFunction) ~= 'function' then return 'callbackFunction is not a function'; end;

    if channel == 'WHISPER' or channel == 'BNET' then
        if issecretvalue(target) then return string.format('%s target is secret', channel); end;
        if not target then return string.format('No %s target', channel); end;
    end;

    if channel == 'BNET' and not DialUpComms.PlayerNameFull then return 'BNET is not available until the player has logged in'; end;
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
    if errorMessage then error(errorMessage); end;

    local messageID = DialUpComms.GenerateUniqueID();
    local fullMessage = message;
    local totalMessageLength = #message;
    local headerLength = DialUpComms.MessageIdLength + DialUpComms.PartNumberMessageLength + #prefix + 1; --we're separating prefix and first message with a semicolon
    local maxLength = DialUpComms.getMaxMessageLengthForChannel(channel);
    local spaceInHeader = maxLength - headerLength;

    if channel == 'BNET' and DialUpComms.PlayerNameFull then
        spaceInHeader = spaceInHeader - (#DialUpComms.PlayerNameFull + 1); --need to provide character name in bnet messages
    end;

    if spaceInHeader < 0 then error('Prefix is too long'); end;

    local parts = 1;

    local partToSendWithHeader = string.sub(message, 1, spaceInHeader);
    local bytesSent = #partToSendWithHeader;

    message = string.sub(message, spaceInHeader + 1, #message);
    local messageLength = #message;
    parts = parts + math.ceil(messageLength / (maxLength - DialUpComms.MessageIdLength - DialUpComms.PartNumberMessageLength));

    local partsEncoded = DialUpComms:EncodeParts(parts);

    if #partsEncoded > DialUpComms.PartNumberMessageLength then error('Message is too long'); end;

    local headerPrio = (parts == 1 or priority == 'URGENT') and priority or 'ALERT'; --header must never be sent after the other parts

    debugPrint('Outgoing message via prefix', prefix, 'length:', totalMessageLength, 'parts:', parts);

    local headerMessage;
    if channel == 'BNET' then
        headerMessage = string.format('%s%s%s:%s:%s', messageID, partsEncoded, prefix, DialUpComms.PlayerNameFull, partToSendWithHeader);
    else
        headerMessage = string.format('%s%s%s:%s', messageID, partsEncoded, prefix, partToSendWithHeader);
    end;
    ---@type DialUpComms.OutgoingPackage
    local package = {
        id = messageID,
        partTable = {headerMessage,},
        target = target,
        channel = channel,
        prefix = prefix,
        startTime = GetTime(),
        confirmedReceivers = {},
        parts = parts,
        statusCallback = statusCallback,
        --needed to rebuild the package if bnet fails
        message = channel == 'BNET' and fullMessage or nil,
        priority = priority,
        callbackFunction = callbackFunction,
        callbackArgument = callbackArgument,
    };
    --single part messages are never resent, so there's no need to keep track of them unless someone's interested in the response
    if parts > 1 or statusCallback or channel == 'BNET' then
        DialUpComms.OutgoingPackages[messageID] = package;

        local timeout = DialUpComms.RetryInterval * (DialUpComms.Retries + 1);
        local function clearPackage()
            if DialUpComms.OutgoingPackages[messageID] ~= package then return; end;
            if not DialUpComms.AddonCommsCurrentlyAllowed() or GetTime() - (package.lastActivity or package.startTime) < timeout or DialUpComms.doesMessageExistInQueue(package.partTable[parts], channel, target) then
                C_Timer.After(timeout, clearPackage);
                return;
            end;
            DialUpComms.OutgoingPackages[messageID] = nil;
            debugPrint('Clearing', messageID, 'due to timeout');
        end;
        C_Timer.After(timeout, clearPackage);
    end;

    DialUpComms:SendOrQueueMessage(DialUpComms.HeaderPrefix, headerMessage, channel, target, headerPrio, callbackFunction, callbackArgument, bytesSent, totalMessageLength);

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
        DialUpComms:SendOrQueueMessage(prefix, messageToSend, channel, target, priority, callbackFunction, callbackArgument, bytesSent, totalMessageLength);
    end;
end;

function DialUpComms.setupQueues()
    ---@diagnostic disable-next-line: redundant-or
    DialUpComms.timers = DialUpComms.timers or {};
    ---@diagnostic disable-next-line: redundant-or
    DialUpComms.queues = DialUpComms.queues or {};
    for i, queueName in ipairs(DialUpComms.queueTypes) do
        DialUpComms.queues[queueName] = DialUpComms.queues[queueName] or {};
        for limitGroup in pairs(DialUpComms.commLimits) do
            DialUpComms.queues[queueName][limitGroup] = DialUpComms.queues[queueName][limitGroup] or {};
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

DialUpComms.init();

DialUpComms.strchar = {};

--base254 because  string.char(0) and string.char(1) cannot be sent over chat channels
for i = 2, 255 do
    local symbol = string.char(i);
    DialUpComms.strchar[i - 2] = symbol;
end;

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
        if not value then return 0; end; --malformed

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
        encoded = DialUpComms.strchar[0] .. encoded;
    end;
    return encoded;
end;

---@return string
function DialUpComms.GenerateUniqueID()
    local ret;
    repeat
        ret = DialUpComms:EncodeNumber(math.random(0, 254 ^ DialUpComms.MessageIdLength - 1));
        while #ret < DialUpComms.MessageIdLength do
            ret = DialUpComms.strchar[0] .. ret;
        end;
    until not DialUpComms.OutgoingPackages[ret];
    return ret;
end;

---@return boolean
function DialUpComms.AddonCommsCurrentlyAllowed()
    if not DialUpComms.CommsAreHooked then return false; end;
    return not DialUpComms.ChatIsRestricted;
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
if IsLoggedIn() and GetNormalizedRealmName() then DialUpComms.OnLogin(); end;
