# DialUpComms
Modern multi-prefix, multi-realm comms lib

## Addressing messages

Use `Name-Realm` for cross-realm whispers and Battle.net messages. A short
name refers to the local realm. Only the addressed character can confirm
a direct message. The reply timeout starts once the last part is sent.

## Send scheduling

All channels share one send timer. Ready messages go out in priority order
across channels. At the same priority, channels take turns, with party,
raid and instance chat sharing one turn. A channel on cooldown waits while
other channels can send. Multipart headers keep the message's priority.

## Unregistering a prefix

```lua
local comms = LibStub("DialUpComms")
comms:RegisterComm("MyPrefix", onMessage)

-- Later, choose one of these calls
comms:UnregisterComm("MyPrefix", onMessage) -- Remove all registrations of this function
comms:UnregisterComm("MyPrefix")            -- Remove all listeners across addons
```

`UnregisterComm` returns `true` if it removed anything and `false` otherwise.
Changes made inside a callback take effect on the next message. Removing the
last listener discards incomplete incoming messages for that prefix and
cancels their pending retries. Sending still works without a listener.
