-- SPDX-License-Identifier: Apache-2.0
-- Original local notifications; not a LibEventDispatcher implementation.
local _, addon = ...
local Dispatcher = {}
Dispatcher.__index = Dispatcher

function Dispatcher.New(onError)
    addon.Check(type(onError) == "function", "A visible notification-error handler is required")
    return setmetatable({ listeners = {}, onError = onError }, Dispatcher)
end

function Dispatcher:Subscribe(callback)
    addon.Check(type(callback) == "function", "A notification callback is required")
    local token = {}
    self.listeners[token] = callback
    return function() self.listeners[token] = nil end
end

function Dispatcher:Publish(event)
    local pending = {}
    for token, callback in pairs(self.listeners) do pending[token] = callback end
    for token, callback in pairs(pending) do
        if self.listeners[token] then
            local ok, message = pcall(callback, addon.Copy(event))
            if not ok then
                self.onError("Ledger saved, but notification failed: " .. tostring(message))
            end
        end
    end
end

addon.Dispatcher = Dispatcher
