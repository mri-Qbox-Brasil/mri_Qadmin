-- Stock belongs to mri_Qbox's vehicles module: read and written only through its exports.
local STOCK_RESOURCE = 'mri_Qbox'

--- O estoque está disponível agora?
--- @return boolean
local function HasStock()
    return Config.Dealership == 'mri' and GetResourceState(STOCK_RESOURCE) == 'started'
end

--- @return table<string, number>|nil estoque por model, ou nil quando indisponível
local function GetStockByModel()
    if not HasStock() then return nil end

    local ok, stocks = pcall(function() return exports[STOCK_RESOURCE]:GetVehicleStocks() end)
    if not ok then
        Debug('error', ('[vehicles] falha ao ler o estoque do %s: %s'):format(STOCK_RESOURCE, tostring(stocks)))
        return nil
    end
    return stocks
end

local SCAN_TIMEOUT_MS = 20000

-- The JS side walks the resource folders in the background; only a rescan waits (it runs inside a callback coroutine).
function GetStreamedModels(rescan)
    local fsBridge = exports[GetCurrentResourceName()]
    pcall(function()
        if rescan then fsBridge:QadminStartStreamScan() end
        local waited = 0
        while rescan and (waited == 0 or fsBridge:QadminIsStreamScanning()) and waited < SCAN_TIMEOUT_MS do
            Wait(100)
            waited = waited + 100
        end
    end)
    local okGet, result = pcall(function() return fsBridge:QadminGetStreamedModels() end)
    return okGet and type(result) == 'table' and result or {}
end

function GetVehiclesList()
    local vehicles = {}
    local baseVehicles

    if GetResourceState('qbx_core') == 'started' then
        local ok, result = pcall(function() return exports.qbx_core:GetVehiclesByName() end)
        baseVehicles = ok and result or nil
    else
        baseVehicles = QBCore.Shared.Vehicles
    end

    if type(baseVehicles) ~= 'table' then
        Debug('error', '[vehicles] nenhuma fonte de veículos disponível (qbx_core/QBCore.Shared.Vehicles)')
        return vehicles
    end

    local dbStocks = GetStockByModel()
    local streamed = GetStreamedModels()

    for model, data in pairs(baseVehicles) do
        local m = data.model or model
        local vehicle = {
            name = data.name,
            hash = data.hash,
            model = m,
            category = data.category,
            brand = data.brand,
            price = data.price,
            addonResource = streamed[tostring(m):lower()],
        }

        if dbStocks then
            vehicle.stock = dbStocks[m] or 0
        end

        vehicles[#vehicles + 1] = vehicle
    end

    table.sort(vehicles, function(a, b) return (a.name or "") < (b.name or "") end)
    return vehicles
end

-- HasPerms (silencioso) de propósito: o client chama a cada abertura do painel pra
-- atualizar a lista, e quem não tem a aba de veículos não deve receber "sem permissão".
lib.callback.register('mri_Qadmin:callback:GetVehicles', function(source, rescan)
    if not HasPerms(source, 'qadmin.page.vehicles') then return nil end
    if rescan then GetStreamedModels(true) end
    return GetVehiclesList()
end)

-- Admin Car
RegisterNetEvent('mri_Qadmin:server:SaveCar', function(mods, vehicle, _, plate)
    local src = source
    if not CheckPerms(src, 'qadmin.action.admincar') then return end

    -- SECURITY: nunca confiar em vehicle.model/hash vindos do cliente.
    -- Resolver o model a partir de QBCore.Shared.Vehicles usando a chave que
    -- o cliente envia em `mods.model` (já vem de lib.getVehicleProperties).
    local modelKey = type(mods) == 'table' and tostring(mods.model or '') or ''
    if modelKey == '' then
        return TriggerClientEvent('QBCore:Notify', src, locale("notifications.cannot_store_veh"), 'error', 3000)
    end

    -- Em FiveM, mods.model é o hash (number/uint). Buscamos o trusted entry
    -- correspondente no shared table.
    local trustedEntry
    for k, v in pairs(QBCore.Shared.Vehicles or {}) do
        if tostring(v.hash) == modelKey or tostring(k) == modelKey then
            trustedEntry = v
            trustedEntry._sharedKey = k
            break
        end
    end
    if not trustedEntry then
        AddLog(src, 'mri_Qadmin', 'vehicles', 'error', locale('audit.admin_car_rejected', modelKey), { received = modelKey })
        return TriggerClientEvent('QBCore:Notify', src, locale("notifications.cannot_store_veh"), 'error', 3000)
    end

    if type(plate) ~= 'string' or #plate == 0 or #plate > 8 then
        return TriggerClientEvent('QBCore:Notify', src, locale("notifications.plate_max"), 'error', 3000)
    end

    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end
    local result = MySQL.query.await('SELECT plate FROM player_vehicles WHERE plate = ?', { plate })

    if not result or result[1] == nil then
        MySQL.insert.await(
        'INSERT INTO player_vehicles (license, citizenid, vehicle, hash, mods, plate, state) VALUES (?, ?, ?, ?, ?, ?, ?)',
            {
                Player.PlayerData.license,
                Player.PlayerData.citizenid,
                trustedEntry.model or trustedEntry._sharedKey,
                trustedEntry.hash,
                json.encode(mods),
                plate,
                0
            })
        MarkDashboardDirty('vehicle_added')
        TriggerClientEvent('QBCore:Notify', src, locale("notifications.veh_owner"), 'success', 5000)
        AddLog(src, 'mri_Qadmin', 'vehicles', 'info', locale('audit.admin_car_saved', trustedEntry.model or trustedEntry._sharedKey, plate), { model = trustedEntry.model, plate = plate })
    else
        TriggerClientEvent('QBCore:Notify', src, locale("notifications.u_veh_owner"), 'error', 3000)
    end
end)

-- Give Car
RegisterNetEvent("mri_Qadmin:server:givecar", function(_, selectedData)
    local src = source

    if not CheckPerms(src, 'qadmin.action.spawn_vehicle') then return end

    local vehmodel = selectedData['Vehicle'] and selectedData['Vehicle'].value
    if type(vehmodel) ~= 'string' or vehmodel == '' or not QBCore.Shared.Vehicles[vehmodel] then
        return QBCore.Functions.Notify(src, locale("notifications.cannot_store_veh"), "error", 5000)
    end

    local vehicleData = lib.callback.await("mri_Qadmin:client:getvehData", src, vehmodel)

    if not vehicleData or not next(vehicleData) then
        return
    end

    local tsrc = tonumber(selectedData['Player'] and selectedData['Player'].value)
    if not tsrc then return end
    local plate = selectedData['Placa (Opcional)'] and selectedData['Placa (Opcional)'].value or vehicleData.plate
    local garage = selectedData['Garagem (Opcional)'] and selectedData['Garagem (Opcional)'].value or Config.DefaultGarage
    local Player = QBCore.Functions.GetPlayer(tsrc)

    if type(plate) ~= 'string' or #plate < 1 then
        plate = vehicleData.plate
    end

    if type(garage) ~= 'string' or #garage < 1 then
        garage = Config.DefaultGarage
    end

    if type(plate) ~= 'string' or #plate > 8 then
        QBCore.Functions.Notify(src, locale("notifications.plate_max"), "error", 5000)
        return
    end

    if not Player then
        QBCore.Functions.Notify(src, locale("notifications.not_online"), "error", 5000)
        return
    end

    if CheckAlreadyPlate(plate) then
        QBCore.Functions.Notify(src, locale("notifications.givecar.plates_alreadyused", plate:upper()), "error", 5000)
        return
    end

    MySQL.insert.await(
    'INSERT INTO player_vehicles (license, citizenid, vehicle, hash, mods, plate, garage, state) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
        {
            Player.PlayerData.license,
            Player.PlayerData.citizenid,
            vehmodel,
            joaat(vehmodel),
            json.encode(vehicleData),
            plate,
            garage,
            1
        })
    MarkDashboardDirty('vehicle_added')

    local targetName = Player.PlayerData.charinfo.firstname .. ' ' .. Player.PlayerData.charinfo.lastname
    QBCore.Functions.Notify(src,
        locale("notifications.givecar.success.source", QBCore.Shared.Vehicles[vehmodel].name, targetName), "success", 5000)
    QBCore.Functions.Notify(Player.PlayerData.source, locale("notifications.givecar.success.target", plate:upper(), garage), "success",
        5000)
    local giveCarData = GetTargetData(tsrc)
    giveCarData.model = vehmodel
    giveCarData.plate = plate
    giveCarData.garage = garage
    AddLog(src, 'mri_Qadmin', 'vehicles', 'info', locale('audit.vehicle_given', vehmodel, targetName, plate), giveCarData)
end)

-- Dedicated event for the Vehicle Wizard (Frontend)
RegisterNetEvent("mri_Qadmin:server:GiveVehicle", function(data)
    local src = source
    if not CheckPerms(src, 'qadmin.action.spawn_vehicle') then return end

    if type(data) ~= 'table' then return end
    local playerId = tonumber(data.playerId)
    local model = data.model
    if type(model) ~= 'string' or model == '' or not QBCore.Shared.Vehicles[model] then
        return QBCore.Functions.Notify(src, locale("notifications.cannot_store_veh"), "error")
    end
    local garage = data.garage or Config.DefaultGarage
    if type(garage) ~= 'string' or garage == '' then garage = Config.DefaultGarage end
    local props = type(data.props) == 'table' and data.props or {}
    local plate = type(props.plate) == 'string' and props.plate:upper() or nil
    if plate and #plate > 8 then
        return QBCore.Functions.Notify(src, locale("notifications.plate_max"), "error")
    end

    local Player = QBCore.Functions.GetPlayer(playerId)
    if not Player then
        QBCore.Functions.Notify(src, locale("notifications.not_online"), "error")
        return
    end

    if not plate or plate == "" then
        plate = GeneratePlate()
    end
    props.plate = plate -- Put plate in overrides for client application

    if CheckAlreadyPlate(plate) then
        QBCore.Functions.Notify(src, locale("notifications.givecar.plates_alreadyused", plate), "error")
        return
    end

    -- Fetch FULL default properties with NATIVE customization from the admin's client
    local vehicleMods = lib.callback.await("mri_Qadmin:client:getvehData", src, model, props)
    if not vehicleMods or not next(vehicleMods) then
        vehicleMods = { model = model, plate = plate } -- Minimum Fallback
    end

    MySQL.insert.await(
        'INSERT INTO player_vehicles (license, citizenid, vehicle, hash, mods, plate, garage, state) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
        {
            Player.PlayerData.license,
            Player.PlayerData.citizenid,
            model,
            joaat(model),
            json.encode(vehicleMods),
            plate,
            garage,
            1
        }
    )

    local vehName = QBCore.Shared.Vehicles[model] and QBCore.Shared.Vehicles[model].name or model
    local targetName = Player.PlayerData.charinfo.firstname .. " " .. Player.PlayerData.charinfo.lastname

    QBCore.Functions.Notify(src, locale("notifications.givecar.success.source", vehName, targetName), "success")
    QBCore.Functions.Notify(Player.PlayerData.source, locale("notifications.givecar.success.target", plate, garage), "success")
    local wizardCarData = GetTargetData(playerId)
    wizardCarData.model = model
    wizardCarData.plate = plate
    wizardCarData.garage = garage
    AddLog(src, 'mri_Qadmin', 'vehicles', 'info', locale('audit.vehicle_given_wizard', model, targetName, plate), wizardCarData)
end)

-- Give Car
RegisterNetEvent("mri_Qadmin:server:SetVehicleState", function(_, selectedData)
    local src = source

    if not CheckPerms(src, 'qadmin.action.change_vehicle_state') then return end

    local plateField = selectedData and selectedData['Plate']
    local stateField = selectedData and selectedData['State']
    if not plateField or not stateField then return end
    local plate = string.upper(plateField.value)
    local state = tonumber(stateField.value)

    if plate:len() > 8 then
        QBCore.Functions.Notify(src, locale("notifications.plate_max"), "error", 5000)
        return
    end

    if not CheckAlreadyPlate(plate) then
        QBCore.Functions.Notify(src, locale("notifications.plate_doesnt_exist", plate), "error", 5000)
        return
    end

    MySQL.update.await('UPDATE player_vehicles SET state = ?, depotprice = ? WHERE plate = ?', { state, 0, plate })

    QBCore.Functions.Notify(src, locale("notifications.state_changed"), "success", 5000)
    AddLog(src, 'mri_Qadmin', 'vehicles', 'info', locale('audit.vehicle_state_set', plate, state), { plate = plate, state = state })
end)

-- Change Plate
RegisterNetEvent('mri_Qadmin:server:ChangePlate', function(newPlate, currentPlate)
    local src = source
    if not CheckPerms(src, 'qadmin.action.change_plate') then return end

    if type(newPlate) ~= 'string' or type(currentPlate) ~= 'string' then return end
    if #newPlate == 0 or #newPlate > 8 then
        return QBCore.Functions.Notify(src, locale("notifications.plate_max"), 'error', 5000)
    end
    if #currentPlate == 0 or #currentPlate > 16 then return end

    newPlate = newPlate:upper()
    currentPlate = currentPlate:upper()

    if newPlate == currentPlate then return end
    if CheckAlreadyPlate(newPlate) then
        return QBCore.Functions.Notify(src, locale("notifications.already_plate"), 'error', 5000)
    end

    if Config.Inventory == 'ox_inventory' then
        exports.ox_inventory:UpdateVehicle(currentPlate, newPlate)
    end

    MySQL.update.await('UPDATE player_vehicles SET plate = ? WHERE plate = ?', { newPlate, currentPlate })
    -- trunkitems/gloveboxitems only exist on qb-style inventories; querying them under ox_inventory errors out.
    if Config.Inventory ~= 'ox_inventory' then
        MySQL.update.await('UPDATE trunkitems SET plate = ? WHERE plate = ?', { newPlate, currentPlate })
        MySQL.update.await('UPDATE gloveboxitems SET plate = ? WHERE plate = ?', { newPlate, currentPlate })
    end
    QBCore.Functions.Notify(src, locale('notifications.plate_changed', currentPlate, newPlate), 'success', 5000)
    AddLog(src, 'mri_Qadmin', 'vehicles', 'info', locale('audit.plate_changed', currentPlate, newPlate), { oldPlate = currentPlate, newPlate = newPlate })
end)

-- Owned vehicles of a character (online or not): the one list behind the Vehicles garage panel and the Players vehicles tab.
lib.callback.register('mri_Qadmin:callback:GetPlayerVehicles', function(src, citizenid)
    if not HasPerms(src, 'qadmin.action.manage_vehicles') and not HasPerms(src, 'qadmin.page.players') then return nil end
    if type(citizenid) ~= 'string' or citizenid == '' then return nil end
    return MySQL.query.await('SELECT vehicle, plate, garage, state, fuel, engine, body FROM player_vehicles WHERE citizenid = ? ORDER BY plate', { citizenid }) or {}
end)

-- Model and saved mods of an owned car, so the admin spawns it as the owner has it.
lib.callback.register('mri_Qadmin:server:GetVehicleByPlate', function(src, plate)
    if not CheckPerms(src, 'qadmin.action.spawn_vehicle') then return nil end
    if type(plate) ~= 'string' or plate == '' then return nil end
    local row = MySQL.single.await('SELECT vehicle, mods FROM player_vehicles WHERE plate = ?', { plate })
    if not row then return nil end
    local ok, mods = pcall(json.decode, row.mods or '')
    return { model = row.vehicle, mods = ok and type(mods) == 'table' and mods or {} }
end)

-- Key scripts check the plate on the server, which sees the client's plate change a moment later.
lib.callback.register('mri_Qadmin:server:WaitVehiclePlate', function(src, netId, plate)
    if not CheckPerms(src, 'qadmin.action.spawn_vehicle') then return false end
    if type(netId) ~= 'number' or type(plate) ~= 'string' then return false end
    local veh = NetworkGetEntityFromNetworkId(netId)
    if veh == 0 then return false end
    local wanted = (plate:gsub('%s', ''):upper())
    return pcall(lib.waitFor, function()
        if DoesEntityExist(veh) and (GetVehicleNumberPlateText(veh):gsub('%s', ''):upper()) == wanted then return true end
    end, nil, 3000)
end)

-- Fix Vehicle for player
RegisterNetEvent('mri_Qadmin:server:FixVehFor', function(_, selectedData)
    -- Consertar o veículo DE OUTRO jogador tem nó próprio (qadmin.action.fix_vehicle_for,
    -- já em PERM_DEFINITIONS e usado no default_actions); checar fix_vehicle deixava quem
    -- só pode consertar o próprio carro mexer no carro dos outros.
    if not CheckPerms(source, 'qadmin.action.fix_vehicle_for') then return end
    local src = source
    local playerField = selectedData and selectedData['Player']
    if not playerField then return end
    local playerId = playerField.value
    local Player = QBCore.Functions.GetPlayer(tonumber(playerId))
    if Player then
        local name = Player.PlayerData.charinfo.firstname .. " " .. Player.PlayerData.charinfo.lastname
        TriggerClientEvent('iens:repaira', Player.PlayerData.source)
        TriggerClientEvent('vehiclemod:client:fixEverything', Player.PlayerData.source)
        QBCore.Functions.Notify(src, locale("notifications.veh_fixed", name), 'success', 7500)
        AddLog(src, 'mri_Qadmin', 'vehicles', 'info', locale('audit.vehicle_repaired_for', name), { target = playerId })
    else
        TriggerClientEvent('QBCore:Notify', src, locale("notifications.not_online"), "error")
    end
end)

-- Delete Vehicle by Plate
RegisterNetEvent('mri_Qadmin:server:DeleteVehicleByPlate', function(_, selectedData)
    local src = source

    if not CheckPerms(src, 'qadmin.action.delete_vehicle') then return end

    local plateField = selectedData and selectedData["Plate"]
    if not plateField then return end
    local plate = plateField.value:upper()

    if plate:len() > 8 then
        QBCore.Functions.Notify(src, locale("notifications.plate_max"), "error", 5000)
        return
    end

    if not CheckAlreadyPlate(plate) then
        QBCore.Functions.Notify(src, locale("notifications.plate_doesnt_exist", plate), "error", 5000)
        return
    end

    -- Apagar dados relacionados
    MySQL.query.await('DELETE FROM player_vehicles WHERE plate = ?', { plate })
    MarkDashboardDirty('vehicle_deleted')

    QBCore.Functions.Notify(src, locale("notifications.veh_deleted", plate), "success", 5000)
    AddLog(src, 'mri_Qadmin', 'vehicles', 'warn', locale('audit.vehicle_deleted_db', plate), { plate = plate })
end)

-- Update Vehicle Stock
lib.callback.register('mri_Qadmin:server:UpdateVehicleStock', function(src, selectedData)
    if not CheckPerms(src, 'qadmin.action.update_vehicle_stock') then return false end

    if not HasStock() then
        QBCore.Functions.Notify(src, locale("notifications.stock_unavailable"), "error")
        return false
    end

    local modelField = selectedData and selectedData["model"]
    local stockField = selectedData and selectedData["stock"]
    if not modelField or not stockField then return false end
    local model = modelField.value
    local stock = tonumber(stockField.value)
    if type(model) ~= 'string' or model == '' or not stock then return false end

    local ok, err = pcall(function() exports[STOCK_RESOURCE]:SetVehicleStock(model, stock) end)
    if not ok then
        Debug('error', ('[vehicles] falha ao gravar estoque de %s: %s'):format(model, tostring(err)))
        QBCore.Functions.Notify(src, locale("notifications.stock_unavailable"), "error")
        return false
    end

    QBCore.Functions.Notify(src, locale('notifications.stock_updated', model), "success")
    AddLog(src, 'mri_Qadmin', 'vehicles', 'info', locale('audit.vehicle_stock_set', model, stock), { model = model, stock = stock })
    return true
end)
