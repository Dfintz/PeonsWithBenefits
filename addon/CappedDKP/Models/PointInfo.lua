-- SPDX-License-Identifier: Apache-2.0
-- Derived from Core Loot Manager, Modules/Rosters/RosterManager/PointInfo.lua.
-- Modified 2026-11-03: standalone namespace, integer DKP, capped refunds and credit helpers;
-- removed CLM utility dependency and decay/rounding configuration.
-- Modified 2026-11-04: exclude separately retained, nonspendable cap reserve from active balance.
-- Copyright 2021-2023 Lantis and the Classic Loot Manager contributors
local _, addon = ...
local PointInfo = {}

function PointInfo:New()
    local o = {}
    setmetatable(o, self)
    self.__index = self
    o.spent = 0
    o.received = 0
    o.blocked = 0
    o.refundForfeited = 0
    return o
end

local function Add(self, param, value)
    addon.Integer(value, "DKP")
    self[param] = self[param] + value
end

function PointInfo:AddSpent(value) Add(self, "spent", value) end
function PointInfo:AddReceived(value) Add(self, "received", value) end
function PointInfo:AddBlocked(value) Add(self, "blocked", value) end
-- Reserved balance is retained history, but is not spendable DKP.
function PointInfo:Balance()
    return self.received - self.spent - (self.refundForfeited or 0) - (self.reserve or 0)
end

function PointInfo:ForfeitRefund(value)
    addon.Integer(value, "Refund overflow", 0)
    self.refundForfeited = (self.refundForfeited or 0) + value
end

function PointInfo:Credit(value, cap)
    addon.Integer(value, "Credit", 0)
    local credited = math.min(value, math.max(0, cap - self:Balance()))
    self:AddReceived(credited)
    self:AddBlocked(value - credited)
    return credited
end

function PointInfo.Attach(record)
    return setmetatable(record, PointInfo)
end

addon.Models.PointInfo = PointInfo
