-- SPDX-License-Identifier: Apache-2.0
-- Derived from Core Loot Manager, Modules/Loot/LootManager/Loot.lua.
-- Modified 2026-11-03: plain immutable-entry snapshots and account identifiers;
-- removed CLM GUID/profile/library dependencies and unused item-link methods.
-- Copyright 2021-2023 Lantis and the Classic Loot Manager contributors
local _, addon = ...
local Loot = {}

function Loot:New(entry, owner)
    local o = {}
    setmetatable(o, self)
    self.__index = self
    o.entry = addon.Copy(entry)
    o.owner = owner
    return o
end

function Loot:Owner() return self.owner end
function Loot:Id() return self.entry.item end
function Loot:Value() return self.entry.cost end
function Loot:Timestamp() return self.entry.time end
function Loot:Creator() return self.entry.actor end
function Loot:Entry() return addon.Copy(self.entry) end

addon.Models.Loot = Loot
