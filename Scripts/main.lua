print("[EasySearch] 0.2.2 Paldex, technology and Palbox search loaded\n")

-- Бюджеты защищают именно работу Lua-мода; ограничения самой игры не меняем.
local MAX_QUERY_BYTES = 256
local MAX_NAME_BYTES = 16384
local MAX_ARRAY_ENTRIES = 4096
local MAX_LOG_MESSAGES = 12
local logCount = 0
local loggedCodes = {}

local function reportOnce(code)
    if loggedCodes[code] or logCount >= MAX_LOG_MESSAGES then return end
    loggedCodes[code] = true
    logCount = logCount + 1
    -- Только фиксированные коды: запросы, имена и текст исключений не пишем.
    print("[EasySearch] " .. code .. "\n")
end

-- Правила обработки текста не зависят от объектов игры.
local function normalizeSearchText(text)
    if type(text) ~= "string" or #text > MAX_NAME_BYTES then
        error("Invalid search text size")
    end
    local characters = {}
    for _, code in utf8.codes(text) do
        if code >= 0x0410 and code <= 0x042F then
            code = code + 0x20 -- А–Я → а–я
        elseif code >= 0x0041 and code <= 0x005A then
            code = code + 0x20 -- A–Z → a–z
        end
        if code == 0x0401 or code == 0x0451 then
            code = 0x0435 -- Ё/ё → е только для сравнения.
        end
        characters[#characters + 1] = utf8.char(code)
    end
    return table.concat(characters)
end

-- Храним только последний запрос, чтобы не нормализовать его для каждой технологии.
local lastQuery
local lastNormalizedQuery
local function prepareQuery(query)
    if type(query) ~= "string" or #query > MAX_QUERY_BYTES then
        reportOnce("QUERY_REJECTED: native search used")
        return nil
    end
    if query == "" then return nil end
    if query == lastQuery then return lastNormalizedQuery end
    if string.find(query, "[%z\1-\31\127]") then
        reportOnce("QUERY_REJECTED: native search used")
        return nil
    end
    -- utf8.codes проверяет кодировку; некорректный ввод не отключает весь мод.
    local ok, normalized = pcall(normalizeSearchText, query)
    if not ok then
        reportOnce("QUERY_REJECTED: native search used")
        return nil
    end
    lastQuery = query
    lastNormalizedQuery = normalized
    return normalized
end

local function matchesSearch(name, normalizedQuery)
    -- true включает буквальный поиск: точка и % не считаются шаблонами.
    return string.find(normalizeSearchText(name), normalizedQuery, 1, true) ~= nil
end

-- Стек связывает данные обработчиков до и после одного вызова.
local savedQueries = {}
local paldexEnabled = true

local function restoreQuery(saved, FilterInfo)
    if not saved.changed then return true end
    local ok = pcall(function() saved.filter.FilterWord = saved.query end)
    if not ok then
        -- Повторно получаем обёртку, если первая запись не удалась.
        ok = pcall(function() FilterInfo:get().FilterWord = saved.query end)
    end
    if ok then saved.changed = false end
    return ok
end

local function writeEntries(results, entries)
    results:Empty()
    for index, entry in ipairs(entries) do results[index] = entry end
end

local paldexRegistered = pcall(RegisterHook,
    "/Script/Pal.PalUIPaldex:GetFilteredDisplayInfoArray",
    function(Context, FilterInfo)
        -- Даже неактивный вызов получает свой кадр для парного post-callback.
        local saved = {}
        table.insert(savedQueries, saved)
        local ok = pcall(function()
            if not paldexEnabled then return end
            saved.filter = FilterInfo:get()
            saved.query = saved.filter.FilterWord:ToString()
            saved.normalized = prepareQuery(saved.query)
            if not saved.normalized then return end
            saved.database = FindFirstOf("PalDatabaseCharacterParameter")
            if not saved.database:IsValid() then
                reportOnce("PALDEX_DATABASE_UNAVAILABLE: native search used")
                return
            end
            -- Отмечаем ДО записи: восстановление нужно и при частичном сбое.
            saved.changed = true
            saved.filter.FilterWord = ""
            saved.active = true
        end)
        if not ok then
            saved.active = false
            paldexEnabled = false
            if not restoreQuery(saved, FilterInfo) then
                reportOnce("PALDEX_QUERY_RESTORE_FAILED: restart required")
            end
            reportOnce("PALDEX_PRE_FAILED: correction disabled until restart")
        end
    end,
    function(Context, ReturnValue, FilterInfo)
        local saved = table.remove(savedQueries)
        if not saved then
            paldexEnabled = false
            reportOnce("PALDEX_STATE_MISSING: correction disabled until restart")
            return
        end
        if not restoreQuery(saved, FilterInfo) then
            paldexEnabled = false
            reportOnce("PALDEX_QUERY_RESTORE_FAILED: restart required")
            return
        end
        if not saved.active or not paldexEnabled then return end

        local results
        local snapshot
        -- Готовим отбор И копию исходного списка до первой записи в TArray.
        local ok, selected = pcall(function()
            if not saved.database:IsValid() then error("Paldex database expired") end
            results = ReturnValue:get()
            if results:GetArrayNum() > MAX_ARRAY_ENTRIES then error("Paldex list budget exceeded") end
            local entries = {}
            snapshot = {}
            results:ForEach(function(index, element)
                local entry = element:get()
                local copy = {
                    Index = entry.Index,
                    IndexSuffix = entry.IndexSuffix:ToString(),
                    CombinedIndexString = entry.CombinedIndexString:ToString(),
                    detailType = entry.detailType,
                    baseCharacterName = entry.baseCharacterName
                }
                snapshot[#snapshot + 1] = copy
                local output = {}
                saved.database:GetLocalizedCharacterName(entry.baseCharacterName, output)
                if output.OutText == nil then
                    error("GetLocalizedCharacterName: OutText missing")
                end
                local name = output.OutText:ToString()
                if matchesSearch(name, saved.normalized) then
                    entries[#entries + 1] = copy
                end
            end)
            return entries
        end)

        if not ok then
            -- Исходный список ещё не изменён; запрос уже восстановлен.
            paldexEnabled = false
            reportOnce("PALDEX_READ_FAILED: correction disabled until restart")
            return
        end
        if not pcall(writeEntries, results, selected) then
            paldexEnabled = false
            -- Откат - попытка восстановления, а не атомарная транзакция.
            if pcall(writeEntries, results, snapshot) then
                reportOnce("PALDEX_WRITE_FAILED: list restored, correction disabled until restart")
            else
                -- Если откат тоже не удался, пробуем убрать частичный список.
                local cleared = pcall(function() results:Empty() end)
                reportOnce(cleared and "PALDEX_ROLLBACK_FAILED: list cleared, restart required"
                    or "PALDEX_RECOVERY_FAILED: restart required")
            end
        end
    end
)
if not paldexRegistered then
    paldexEnabled = false
    reportOnce("PALDEX_REGISTRATION_FAILED: native search used")
end

-- Технологии загружаются позже основного мода. Уведомление о создании
-- экрана подключает обработчик, когда его Blueprint уже находится в памяти.
local technologyClass = "/Game/Pal/Blueprint/UI/UserInterface/MainMenu/Technology/"
    .. "WBP_MainMenu_Technology_00.WBP_MainMenu_Technology_00_C"
local technologyTarget = technologyClass .. ":GetNameFilter"
local technologyRegistered = false
local technologyEnabled = true
local technologyRegistrationAttempts = 0
local technologyTextUtility
local technologyItemUtility
local technologyUIUtility

local function checkTechnologyBudget(data)
    local count = data.UnlockItemRecipes:GetArrayNum() + data.UnlockBuildObjects:GetArrayNum()
    if count > MAX_ARRAY_ENTRIES then error("Technology list budget exceeded") end
end

local function getTechnologySearchNames(context, data)
    if not technologyTextUtility or not technologyTextUtility:IsValid() then
        technologyTextUtility = StaticFindObject("/Script/Pal.Default__PalMasterDataTablesUtility")
    end
    if not technologyUIUtility or not technologyUIUtility:IsValid() then
        technologyUIUtility = StaticFindObject("/Script/Pal.Default__PalUIUtility")
    end
    if not technologyTextUtility:IsValid() or not technologyUIUtility:IsValid() then
        error("Technology name utilities unavailable")
    end

    local names = {}
    local function collect(array, isItem)
        array:ForEach(function(_, element)
            local output = {}
            local id = element:get()
            if isItem then
                if not technologyItemUtility or not technologyItemUtility:IsValid() then
                    technologyItemUtility = StaticFindObject("/Script/Pal.Default__PalUtility")
                end
                if not technologyItemUtility:IsValid() then error("Item utility unavailable") end
                local manager = technologyItemUtility:GetItemIDManager(context)
                if not manager:IsValid() then error("Item manager unavailable") end
                local item = manager:GetStaticItemData(id)
                -- В списке рецептов встречаются ID без карточки (например CarbonFiber2).
                if not item:IsValid() then return end
                local nameInfo = {}
                item:GetNameMsgId(nameInfo)
                if nameInfo.OutMsgID == nil then error("Item name key missing") end
                if nameInfo.OutMsgID:ToString() == "None" then
                    return
                end
                -- ItemName = 11 в проверенной версии игры.
                output.outName = technologyTextUtility:GetLocalizedText(context, 11, nameInfo.OutMsgID)
            else
                technologyUIUtility:GetMapObjectName(context, element:get(), output)
            end
            if output.outName == nil then error("PalUIUtility: outName missing") end
            local text = output.outName
            local convert = text.ToString
            names[#names + 1] = convert(text)
        end)
    end
    collect(data.UnlockItemRecipes, true)
    collect(data.UnlockBuildObjects, false)
    -- Категория TechnologyName = 18 в проверенной версии игры.
    local rawText = technologyTextUtility:GetLocalizedText(context, 18, data.Name)
    local rawName = rawText:ToString()
    if not string.find(rawName, "<", 1, true) then names[#names + 1] = rawName end
    return names
end

local function filterTechnology(Context, Filter, TechData, Result)
    if not technologyEnabled then return end
    local writeAttempted = false
    local ok = pcall(function()
        local query = Filter:get():ToString()
        -- Сохраняем исходные совпадения игры, добавляем только недостающие.
        if query == "" then return end
        local nativeResult = Result:get()
        if nativeResult then return end
        local normalizedQuery = prepareQuery(query)
        if not normalizedQuery then return end
        local data = TechData:get()
        checkTechnologyBudget(data)
        local context = Context:get()
        local nameMatch = false
        for _, name in ipairs(getTechnologySearchNames(context, data)) do
            if matchesSearch(name, normalizedQuery) then
                nameMatch = true
                break
            end
        end
        if not nameMatch then return end

        -- Правила скрытых технологий оставляем игре. Передаём копию массива,
        -- поскольку ItemIds - изменяемый reference/out-параметр.
        local itemIds = {}
        data.UnlockItemRecipes:ForEach(function(_, element)
            itemIds[#itemIds + 1] = element:get()
        end)
        local output = {}
        context:IsSkillUnlockMask(itemIds, output)
        if type(output.Masked) ~= "boolean" then
            error("IsSkillUnlockMask: boolean Masked missing")
        end
        -- Return - выходной параметр, а не возвращаемое значение функции.
        if not output.Masked then
            writeAttempted = true
            Result:set(true)
        end
    end)
    if not ok then
        technologyEnabled = false
        if writeAttempted and not pcall(function() Result:set(false) end) then
            reportOnce("TECHNOLOGY_RESULT_RESTORE_FAILED: restart required")
        end
        reportOnce("TECHNOLOGY_FAILED: correction disabled until restart")
    end
end

local function registerTechnologySearch()
    if technologyRegistered or technologyRegistrationAttempts >= 3 then return end
    technologyRegistrationAttempts = technologyRegistrationAttempts + 1
    local ok = pcall(function()
        if not StaticFindObject(technologyTarget):IsValid() then
            technologyRegistrationAttempts = technologyRegistrationAttempts - 1
            return
        end
        -- Для /Game/ этот callback выполняется после Blueprint-функции.
        RegisterHook(technologyTarget, filterTechnology)
        technologyRegistered = true
    end)
    if ok and technologyRegistered then
        reportOnce("Technology search hook registered automatically")
    elseif not ok then
        reportOnce("TECHNOLOGY_REGISTRATION_FAILED: native search used")
    end
end

local technologyNotificationRegistered = pcall(NotifyOnNewObject, technologyClass, function()
    registerTechnologySearch()
end)
if not technologyNotificationRegistered then
    reportOnce("TECHNOLOGY_NOTIFICATION_FAILED: automatic loading unavailable")
end
-- Также поддерживаем уже загруженный экран при старте скрипта.
registerTechnologySearch()

-- BEGIN PALBOX
do
local screenClass = "/Game/Pal/Blueprint/UI/UserInterface/IngameMenu/PalBox/"
    .. "WBP_IngameMenu_PalBox.WBP_IngameMenu_PalBox_C"
local globalScreenClass = "/Game/Pal/Blueprint/UI/UserInterface/IngameMenu/PalBox/Global/WBP_IngameMenu_PalBoxGlobal.WBP_IngameMenu_PalBoxGlobal_C"
local globalMenuClass = "/Game/Pal/Blueprint/UI/GlobalPalStorage/WBP_GlobalPalStorage_ForDisplay.WBP_GlobalPalStorage_ForDisplay_C"
local globalCloseHook = globalScreenClass .. ":Destruct"
local globalDestructHook = globalMenuClass .. ":Destruct"
local listClass = "/Game/Pal/Blueprint/UI/UserInterface/Common/WBP_BoxPalList.WBP_BoxPalList_C"
local menuClass = "/Game/Pal/Blueprint/UI/PalStorage/WBP_PalStorageMenu.WBP_PalStorageMenu_C"
local pageHook = listClass .. ":OnUpdatePagePalBoxList"
local closeHook = screenClass .. ":AnmEvent_Close"
local destructHook = menuClass .. ":Destruct"
local baseClass = "/Game/Pal/Blueprint/UI/UserInterface/Common/WBP_BoxPalListBase.WBP_BoxPalListBase_C"
local tickHook = baseClass .. ":Tick"
-- OnClicked требует UObject + UFunction. ResetCursor без аргументов служит
-- мостом к Lua: на нашей кнопке он только сбрасывает переопределение курсора.
local clickHook = "/Script/UMG.Widget:ResetCursor"
local hooks = {}
local active
local queued = false
local showField
local renderResults
local readBatch
local finishSelection
local resultsPerPage = 6
local function report(code) reportOnce("PALBOX_" .. code) end

local function valid(object)
    return object ~= nil and object:IsValid()
end

local function same(a, b)
    return valid(a) and valid(b) and a:GetAddress() == b:GetAddress()
end

local function isGlobal(screen)
    local class = StaticFindObject(globalScreenClass)
    return valid(class) and valid(screen) and screen:IsA(class)
end

local function findScreen(list)
    local ordinary, global = StaticFindObject(screenClass), StaticFindObject(globalScreenClass)
    local outer = list:GetOuter()
    for _ = 1, 8 do
        if not valid(outer) then return end
        if (valid(ordinary) and outer:IsA(ordinary)) or (valid(global) and outer:IsA(global)) then
            if same(outer.WBP_BoxPalList, list) then return outer end
            return
        end
        outer = outer:GetOuter()
    end
end

local function findMenu(screen)
    local global = isGlobal(screen)
    local class = StaticFindObject(global and globalMenuClass or menuClass)
    if not valid(class) then return end
    local outer = screen:GetOuter()
    for _ = 1, 8 do
        if not valid(outer) then return end
        if outer:IsA(class) then
            local child = global and outer.WBP_IngameMenu_PalBoxGlobal or outer.WBP_IngameMenu_PalBox
            if same(child, screen) then return outer end
            return
        end
        outer = outer:GetOuter()
    end
end

local function canvasFor(state)
    return state.canvas or state.screen.Canvas_PalBox
end

local function layoutFor(state, slot, x, y, width, height)
    slot:SetPosition({X = state.global and 0 or x, Y = y})
    slot:SetSize({X = state.global and state.fieldWidth or width, Y = height})
end

local function prepareGlobalCanvas(state)
    local list = state.screen.WBP_BoxPalList
    local parent, reference = list:GetParent(), list.Slot
    local canvasClass = StaticFindObject("/Script/UMG.CanvasPanel")
    local slotClass = StaticFindObject("/Script/UMG.CanvasPanelSlot")
    if not valid(parent) or not valid(reference) or not valid(canvasClass)
        or not valid(slotClass) or not parent:IsA(canvasClass) or not reference:IsA(slotClass) then
        error("Global layout is not a canvas slot")
    end
    local canvas = StaticConstructObject(canvasClass, state.screen.WidgetTree)
    if not valid(canvas) then error("Global canvas construction failed") end
    state.canvas = canvas
    local slot = parent:AddChildToCanvas(canvas)
    slot:SetAnchors(reference:GetAnchors())
    slot:SetOffsets(reference:GetOffsets())
    slot:SetAlignment(reference:GetAlignment())
    slot:SetZOrder(200)
    canvas:SetVisibility(4) -- SelfHitTestInvisible: children still accept input.
    local width = reference:GetSize().X
    state.fieldWidth = (type(width) == "number" and width >= 200 and width <= 1000) and width or 480
end

local function setDetailEnabled(state, enabled)
    if not state.global then return end
    local menu = findMenu(state.screen)
    if not valid(menu) then error("Global menu unavailable") end
    local name = "Set Enable Show Pal Status Action"
    local fn = StaticFindObject(globalMenuClass .. ":" .. name)
    if not valid(fn) then error("Detail action function unavailable") end
    local count, boolean = 0, true
    fn:ForEachProperty(function(parameter)
        local parameterName = parameter:GetFName():ToString()
        if parameterName == "bIsEnableAction" then
            count = count + 1
            boolean = boolean and parameter:IsA(PropertyTypes.BoolProperty)
        elseif parameterName ~= "K2Node_CreateDelegate_OutputDelegate"
            and parameterName ~= "CallFunc_RegisterActionBinding_ReturnValue" then
            boolean = false
        end
    end)
    if count ~= 1 or not boolean then error("Detail action signature unverified") end
    menu[name](menu, enabled)
    state.detailDisabled = not enabled
end

-- CommonUI resolves action rows separately from EditableTextBox character editing.
-- Only mask the BackSpace key while this field is focused; never edit disk assets.
local function restoreBackspace(state, destroyingMenu)
    local changed = state.backspaceKeys
    state.backspaceKeys = nil
    for _, item in ipairs(changed or {}) do
        if valid(item.owner) then
            local current = item.info.Key.KeyName:ToString()
            -- Do not overwrite an unrelated remapping performed by another mod.
            if current == "None" then item.info.Key.KeyName = FName(item.original) end
        end
    end
    if state.backspaceBindingsRefreshed then
        state.backspaceBindingsRefreshed = nil
        if not destroyingMenu then
            local menu = findMenu(state.screen)
            if valid(menu) then
                menu:ClearCancelAction()
                menu:ResetCancelAction()
            end
        end
    end
end

local function maskBackspace(state)
    if state.backspaceKeys or state.backspaceMapFailed then return end
    state.backspaceKeys = {}
    local ok, err = pcall(function()
        local tables = FindAllOf("DataTable") or {}
        for _, owner in ipairs(tables) do
            if valid(owner) then
                local shape = owner:GetRowStruct()
                -- GetRowStruct returns a generic UObject in UE4SS (LuaUDataTable.cpp),
                -- not the UStruct wrapper that exposes GetSuperStruct.
                -- Use conservative name filtering then validate the actual key fields.
                local shapeName = valid(shape) and shape:GetFName():ToString() or ""
                local compatible = shapeName == "CommonInputActionDataBase"
                    or shapeName:find("InputAction", 1, true) ~= nil
                if compatible then
                    owner:ForEachRow(function(rowName, row)
                        -- An input table can still be unrelated; unsupported layouts are read-only.
                        local readable, info, key = pcall(function()
                            local input = row.KeyboardInputTypeInfo
                            return input, input.Key.KeyName:ToString()
                        end)
                        if readable and key == "BackSpace" then
                            state.backspaceKeys[#state.backspaceKeys + 1] = {
                                owner=owner, info=info, original=key, rowName=tostring(rowName),
                            }
                            info.Key.KeyName = FName("None")
                            if info.Key.KeyName:ToString() ~= "None" then error("Key write not applied") end
                        end
                    end)
                end
            end
        end
        if #state.backspaceKeys == 0 then error("No CommonUI BackSpace mapping found") end
        local menu = findMenu(state.screen)
        if not valid(menu) then error("Menu unavailable for native cancel refresh") end
        -- Register again while the keyboard cancel row is masked. Existing bindings
        -- may retain the key chosen at registration. Preserve the separate UIEscape row.
        state.backspaceBindingsRefreshed = true
        menu:ClearCancelAction()
        menu:ResetCancelAction()
    end)
    if not ok then
        state.backspaceMapFailed = true
        report("BACKSPACE_MAPPING_FAILED")
        restoreBackspace(state)
    end
end

local function restoreCancel(state)
    restoreBackspace(state)
    if state.detailDisabled then setDetailEnabled(state, true) end
    if not state.cancelCleared then return end
    local menu = findMenu(state.screen)
    if not valid(menu) then error("Storage menu unavailable for restoration") end
    menu:ResetCancelAction()
    state.cancelCleared = false
end

local function clearHighlight(state)
    local mark = state.highlight
    state.highlight = nil
    for _, frame in ipairs(mark and mark.frames or {}) do
        if valid(frame) then frame:RemoveFromParent() end
    end
    if mark and valid(mark.widget) then mark.widget:SetRenderScale(mark.scale) end
end

local function clearResults(state)
    for _, button in ipairs(state.buttons or {}) do
        if valid(button.widget) then
            local ok = pcall(function()
                button.widget.OnClicked:Remove(button.widget, FName("ResetCursor"))
            end)
            if not ok then report("RESULT_CLICK_UNBIND_FAILED") end
        end
    end
    for _, widget in ipairs(state.resultWidgets or {}) do
        if valid(widget) then widget:RemoveFromParent() end
    end
    state.resultWidgets, state.buttons = {}, {}
    local blocked = state.blockedList
    if blocked and valid(blocked.widget) then
        blocked.widget:SetVisibility(blocked.visibility)
    end
    state.blockedList = nil
    state.selection = nil
end

local function clear(destroyingMenu)
    local old = active
    active = nil
    -- Shared action data must be restored even when the native menu is being destroyed.
    if old and not pcall(restoreBackspace, old, destroyingMenu) then report("BACKSPACE_RESTORE_FAILED") end
    if old and old.cancelCleared and not destroyingMenu and not pcall(restoreCancel, old) then
        report("MENU_CANCEL_RESTORE_FAILED")
    end
    if old and not destroyingMenu and not pcall(clearHighlight, old) then report("HIGHLIGHT_CLEANUP_FAILED") end
    if old and not pcall(clearResults, old) then report("RESULTS_CLEANUP_FAILED") end
    if old and valid(old.field) then old.field:RemoveFromParent() end
    if old and valid(old.canvas) then old.canvas:RemoveFromParent() end
end

local function keyFromId(id)
    local guid = id and id.InstanceId
    if not guid then return end
    local a, b, c, d = guid.A, guid.B, guid.C, guid.D
    if type(a) ~= "number" or type(b) ~= "number" or type(c) ~= "number" or type(d) ~= "number" then return end
    if a == 0 and b == 0 and c == 0 and d == 0 then return end
    return table.concat({a, b, c, d}, ":")
end

local function instanceKey(slot)
    if not valid(slot) or slot:IsEmpty() ~= false then return end
    local handle = slot:GetHandle()
    if not valid(handle) then return end
    return keyFromId(handle:GetIndividualID()), handle
end

local function addHighlightFrame(state)
    local mark = state.highlight
    -- Своя рамка внутри ячейки масштабируется вместе с портретом.
    -- Штатный FocusedFrame не меняем: им управляют hover/focus-анимации игры.
    local canvas = mark.widget.CanvasPanel_36
    local class = StaticFindObject("/Script/UMG.Image")
    if not valid(canvas) or not valid(class) then error("Highlight canvas unavailable") end
    local function outline(thickness, inset, color, z)
        local edges = {
            {0, 0, 1, 0, inset, inset, inset, thickness},
            {0, 1, 1, 1, inset, -inset - thickness, inset, thickness},
            {0, 0, 0, 1, inset, inset, thickness, inset},
            {1, 0, 1, 1, -inset - thickness, inset, thickness, inset}
        }
        for _, edge in ipairs(edges) do
            local image = StaticConstructObject(class, state.screen.WidgetTree)
            if not valid(image) then error("Highlight image unavailable") end
            mark.frames[#mark.frames + 1] = image
            local brush = image.Brush
            brush.DrawAs = 3 -- Image: сплошная заливка без текстуры.
            image:SetBrush(brush)
            image:SetColorAndOpacity(color)
            image:SetVisibility(3) -- Рамка не перехватывает мышь.
            local slot = canvas:AddChildToCanvas(image)
            if not valid(slot) then error("Highlight slot unavailable") end
            slot:SetAnchors({Minimum = {X = edge[1], Y = edge[2]}, Maximum = {X = edge[3], Y = edge[4]}})
            slot:SetOffsets({Left = edge[5], Top = edge[6], Right = edge[7], Bottom = edge[8]})
            slot:SetZOrder(z)
        end
    end
    outline(5, 0, {R = 0.01, G = 0.025, B = 0.035, A = 1}, 100)
    outline(2, 1, {R = 0.05, G = 0.95, B = 1, A = 1}, 101)
end

local function markSlot(state, list, match)
    local result = {}
    list:FindWidgetBySlot(match, result)
    if not valid(result.Widget) then return report("TARGET_WIDGET_UNAVAILABLE") end
    clearHighlight(state)
    result.Widget:Focus()
    local scale = result.Widget.RenderTransform.Scale
    state.highlight = {widget = result.Widget, scale = {X = scale.X, Y = scale.Y}, frames = {}}
    result.Widget:SetRenderScale({X = scale.X * 1.18, Y = scale.Y * 1.18})
    if not pcall(addHighlightFrame, state) then
        for _, frame in ipairs(state.highlight.frames) do
            if valid(frame) then frame:RemoveFromParent() end
        end
        state.highlight.frames = {}
        report("TARGET_FRAME_FAILED")
    end
end

local function onPage(Context, Page, SlotList)
    local list = Context:get()
    if not valid(list) then return end
    local screen = findScreen(list)
    if not valid(screen) then return end
    if not active or not same(active.screen, screen) then
        clear()
        active = {screen = screen, global = isGlobal(screen)}
    end
    local state = active
    clearHighlight(state)
    state.page = Page:get()
    local base = list.WBP_BoxPalListBase
    state.baseAddress = valid(base) and base:GetAddress() or nil
    if hooks[tickHook] and hooks[state.global and globalDestructHook or destructHook] and not state.fieldAttempted then
        state.fieldAttempted = true
        if state.global then
            state.fieldDelay = 3
        elseif not pcall(showField, state) then report("FIELD_FAILED") end
    end

    local array = SlotList:get()
    local count = array:GetArrayNum()
    state.referenceSlot, state.referenceOffset = nil, nil
    local pending = state.pending
    if count > 0 and count <= 64 then
        local offset = 0
        array:ForEach(function(_, element)
            if not state.referenceSlot then
                local slot = element:get()
                if valid(slot) then state.referenceSlot, state.referenceOffset = slot:GetAddress(), offset end
                offset = offset + 1
            end
        end)
    end
    if not pending then return end
    state.pending = nil
    if state.page ~= pending.page or os.time() > pending.expires then return report("PAGE_CHANGE_NOT_CONFIRMED") end
    if count < 1 or count > 64 then return report("TARGET_PAGE_INVALID") end
    local match
    array:ForEach(function(_, element)
        local slot = element:get()
        if instanceKey(slot) == pending.key then match = slot end
    end)
    if not valid(match) then return report("TARGET_NOT_IN_PAGE") end
    markSlot(state, list, match)
end

showField = function(state)
    if not valid(state.field) then
        -- Этот класс используется штатным окном ввода имени в Palworld.
        local class = StaticFindObject("/Script/Pal.PalEditableTextBox")
        local tree = state.screen.WidgetTree
        if state.global and not valid(state.canvas) then prepareGlobalCanvas(state) end
        local canvas = canvasFor(state)
        if not valid(class) or not valid(tree) or not valid(canvas) then return report("FIELD_PARENT_UNAVAILABLE") end
        local field = StaticConstructObject(class, tree)
        if not valid(field) then return report("FIELD_CONSTRUCTION_FAILED") end
        state.field = field
        field.ClearKeyboardFocusOnCommit = false
        local styled = pcall(function()
            local style = field.WidgetStyle
            local normal = {R = 0.13, G = 0.17, B = 0.18, A = 0.96}
            local focus = {R = 0.17, G = 0.24, B = 0.27, A = 0.98}
            style.BackgroundImageNormal.TintColor.SpecifiedColor = normal
            style.BackgroundImageHovered.TintColor.SpecifiedColor = focus
            style.BackgroundImageFocused.TintColor.SpecifiedColor = focus
            style.TextStyle.Font.Size = 16
        end)
        if not styled then report("FIELD_STYLE_FAILED") end
        local slot = canvas:AddChildToCanvas(field)
        if not valid(slot) then error("Canvas slot missing") end
        layoutFor(state, slot, 30, state.global and -180 or -18, 520, 30)
        field:SetForegroundColor({R = 0.86, G = 0.91, B = 0.93, A = 1})
        field:SetHintText(FText("Имя вида или кличка"))
        report(state.global and "GLOBAL_FIELD_CREATED" or "FIELD_CREATED")
    end
end

local function updateFocus(Context, _, delta)
    local state = active
    if not state or not state.baseAddress then return end
    local base = Context:get()
    if not valid(base) or base:GetAddress() ~= state.baseAddress then return end
    if state.fieldDelay then
        if not valid(state.screen) or not state.screen:IsVisible() then return end
        if state.fieldDelay > 0 then
            state.fieldDelay = state.fieldDelay - 1
            return
        end
        state.fieldDelay = nil
        if not pcall(showField, state) then report("FIELD_FAILED") end
        return
    end
    if not valid(state.field) or not valid(state.screen) then return end
    if state.scan and not state.screen:IsVisible() then
        state.scan, state.results, state.queryText = nil, {}, nil
        clearResults(state)
        return
    end
    local dt = 0
    if state.scan or (state.syncCooldown or 0) > 0 then
        dt = type(delta) == "number" and delta or (delta and delta:get() or 0)
        state.syncCooldown = math.max(0, (state.syncCooldown or 0) - math.min(0.25, math.max(0, dt)))
    end
    if state.queryText and state.field:GetText():ToString() ~= state.queryText then
        state.scan, state.results, state.queryText = nil, {}, nil
        clearResults(state)
    end
    if state.selection and not pcall(finishSelection, state) then
        report("RESULT_RELEASE_FAILED")
        clearResults(state)
    end
    if state.scan and not state.selection then
        if not pcall(readBatch, state, dt) then
            state.scan = nil
            report("SEARCH_READ_FAILED")
            renderResults(state, "Не удалось прочитать Палбокс. Повтори поиск")
        end
    end
    local focused = state.field:HasKeyboardFocus()
    if focused and state.global and not state.detailDisabled and not state.detailDisableFailed then
        local ok, err = pcall(setDetailEnabled, state, false)
        if not ok then
            state.detailDisableFailed = true
            report("DETAIL_ACTION_DISABLE_FAILED")
        end
    end
    if state.global then
        -- Preserve native Escape consumption. Mask only the competing BackSpace key.
        if focused then maskBackspace(state)
        else
            restoreBackspace(state)
            if state.detailDisabled then restoreCancel(state) end
        end
        return
    end
    if focused and not state.cancelCleared then
        local menu = findMenu(state.screen)
        if not valid(menu) or not hooks[state.global and globalDestructHook or destructHook] then return report("MENU_CANCEL_SCOPE_UNAVAILABLE") end
        state.cancelCleared = true
        menu:ClearCancelAction()
    elseif not focused and state.cancelCleared then
        restoreCancel(state)
    end
end

local normalize = normalizeSearchText

local function getStorage(state)
    local controller = state.screen:GetOwningPlayer()
    if not valid(controller) then return end
    local player = controller.PlayerState
    if valid(player) then return player:GetPalStorage(), player, controller end
end

local function addResultWidget(state, widget, y, height)
    state.stage = "RESULTS_LAYOUT"
    state.resultWidgets[#state.resultWidgets + 1] = widget
    local slot = canvasFor(state):AddChildToCanvas(widget)
    if not valid(slot) then error("Results canvas slot missing") end
    layoutFor(state, slot, 30, y, 520, height)
    slot:SetZOrder(100)
end

local function styleResultText(widget, size)
    local font = widget.Font
    font.Size = size
    -- Передаём полную структуру шрифта, сохраняя вложенные ресурсы.
    widget:SetFont(font)
    widget:SetColorAndOpacity({
        SpecifiedColor = {R = 0.90, G = 0.96, B = 0.98, A = 1},
        ColorUseRule = 0
    })
end

renderResults = function(state, message)
    state.stage = "RESULTS_CLEAR"
    clearResults(state)
    state.stage = "GRID_STATE_READ"
    local list = state.screen.WBP_BoxPalList
    if not valid(list) then error("Palbox list unavailable") end
    state.blockedList = {widget = list, visibility = list:GetVisibility()}
    state.stage = "GRID_INPUT_BLOCK"
    list:SetVisibility(3) -- Видна, но не принимает ввод под панелью результатов.
    local tree = state.screen.WidgetTree
    state.stage = "RESULTS_CLASSES"
    local textClass = StaticFindObject("/Script/UMG.TextBlock")
    local buttonClass = StaticFindObject("/Script/UMG.Button")
    if not valid(tree) then
        report("RESULTS_TREE_UNAVAILABLE")
        error("Results tree unavailable")
    end
    if not valid(textClass) then
        report("RESULTS_TEXT_CLASS_UNAVAILABLE")
        error("Results text class unavailable")
    end
    if not valid(buttonClass) then
        report("RESULTS_BUTTON_CLASS_UNAVAILABLE")
        error("Results button class unavailable")
    end

    local results = state.results
    local lastPage = math.max(1, math.ceil(#results / resultsPerPage))
    local first = (state.resultPage - 1) * resultsPerPage + 1
    local visibleRows = math.max(0, math.min(resultsPerPage, #results - first + 1))
    local navigationRows = (state.resultPage > 1 and 1 or 0) + (state.resultPage < lastPage and 1 or 0)
    local height = message and 56 or (52 + (visibleRows + navigationRows) * 36)
    local background = StaticConstructObject(buttonClass, tree)
    if not valid(background) then error("Results background unavailable") end
    addResultWidget(state, background, 80, height)
    state.stage = "RESULTS_BACKGROUND"
    background.IsFocusable = false
    background:SetBackgroundColor({R = 0.025, G = 0.045, B = 0.055, A = 1})
    background:SetVisibility(3) -- Подложка не перехватывает клики.
    local header = StaticConstructObject(textClass, tree)
    if not valid(header) then error("Results header unavailable") end
    addResultWidget(state, header, 88, 26)
    state.stage = "RESULTS_HEADER_STYLE"
    if not pcall(styleResultText, header, 16) then report("RESULTS_HEADER_STYLE_FAILED") end
    state.stage = "RESULTS_HEADER_TEXT"
    local title = string.format("Найдено: %d  ·  %d/%d", #results, state.resultPage, lastPage)
    if state.status then
        title = #results == 0 and state.status or (title .. "  ·  " .. state.status)
    end
    header:SetText(FText(message or title))
    if message then return end

    local function addButton(label, y, row, direction)
        local button = StaticConstructObject(buttonClass, tree)
        local text = StaticConstructObject(textClass, tree)
        if not valid(button) or not valid(text) then error("Results button unavailable") end
        button.IsFocusable = false
        addResultWidget(state, button, y, 32)
        -- DownAndUp = 0: штатная кнопка захватывает мышь до завершения щелчка.
        button:SetClickMethod(0)
        if not hooks[clickHook] then error("Result click hook unavailable") end
        button.OnClicked:Add(button, FName("ResetCursor"))
        state.stage = "RESULT_ROW_STYLE"
        button:SetBackgroundColor({R = 0.10, G = 0.16, B = 0.19, A = 1})
        text:SetText(FText(label))
        if not pcall(styleResultText, text, 15) then report("RESULT_ROW_STYLE_FAILED") end
        state.stage = "RESULT_ROW_CONTENT"
        text:SetVisibility(3)
        button:SetContent(text)
        state.buttons[#state.buttons + 1] = {widget = button, row = row, direction = direction}
    end

    for i = first, math.min(#results, first + resultsPerPage - 1) do
        local row = results[i]
        local label = row.name:gsub("[%z\1-\31\127]", " ")
        addButton(string.format("%s  ·  Ящик %d, ячейка %d", label, row.page + 1, row.offset + 1),
            122 + (i - first) * 36, row)
    end
    local navigationY = 122 + visibleRows * 36
    if state.resultPage > 1 then
        addButton("Предыдущие совпадения", navigationY, nil, -1)
        navigationY = navigationY + 36
    end
    if state.resultPage < lastPage then addButton("Следующие совпадения", navigationY, nil, 1) end
end

-- На клиенте ID занятой ячейки и данные пала могут прийти в разные кадры.
-- Между кадрами храним номера ячеек и строки, без ссылок на объекты палов.
local batchSize, retryInterval, pageTimeout, searchTimeout = 90, 0.10, 1.5, 15
local requestInterval, maxPageRequests = 0.25, 60

local function readSlot(scan, storage, database, page, offset)
    local slot = storage:GetSlot(page, offset)
    if not valid(slot) then return false end
    local empty = slot:IsEmpty()
    if empty == true then
        return not scan.guest or not keyFromId(slot.ReplicateHandleID)
    end
    if empty ~= false then return false end
    local key, handle = instanceKey(slot)
    if not key or scan.seen[key] then return false end
    local parameter = handle:TryGetIndividualParameter()
    if not valid(parameter) and scan.guest then
        parameter = slot.ReplicateIndividualParameter
        if not valid(parameter) or keyFromId(parameter.IndividualId) ~= key then return false end
    end
    if not valid(parameter) then return false end
    local localized, nickname = {}, {}
    database:GetLocalizedCharacterName(parameter:GetCharacterID(), localized)
    parameter:GetNickname(nickname)
    local species, name = localized.OutText:ToString(), nickname.outName:ToString()
    if species == "" or #species > MAX_NAME_BYTES or #name > MAX_NAME_BYTES then return false end
    if normalize(species):find(scan.query, 1, true) or normalize(name):find(scan.query, 1, true) then
        local label = (name == "" or name == species) and species or (name .. " - " .. species)
        scan.results[#scan.results + 1] = {name = label, key = key, page = page, offset = offset}
    end
    scan.seen[key] = true
    return true
end

-- Только штатная синхронизация одной страницы собственного открытого Палбокса.
local function requestPage(state, scan, storage, player, controller, page)
    if not scan.guest or scan.requests >= maxPageRequests or page < 0 or page >= scan.pages
        or player:HasAuthority() ~= false or controller:IsLocalController() ~= true then return false end
    if not state.referenceSlot or state.page < 0 or state.page >= scan.pages
        or (state.referenceOffset or 0) >= scan.width then return false end
    local reference = storage:GetSlot(state.page, state.referenceOffset or 0)
    if not valid(reference) or reference:GetAddress() ~= state.referenceSlot then return false end
    local fn = StaticFindObject("/Script/Pal.PalPlayerState:RequestPalBoxSyncPage_ToServer")
    if not valid(fn) then return false end
    local count, matches = 0, false
    fn:ForEachProperty(function(p)
        count = count + 1
        matches = p:GetFName():ToString() == "pageIndex" and p:IsA(PropertyTypes.IntProperty)
    end)
    if count ~= 1 or not matches then return false end
    state.syncCooldown = requestInterval
    scan.requests = scan.requests + 1
    player:RequestPalBoxSyncPage_ToServer(page)
    report("PAGE_SYNC_REQUESTED")
    return true
end

local function publish(state, scan, done)
    state.results, state.resultStorage, state.resultPlayer = scan.results, scan.storageAddress, scan.playerAddress
    if done then
        state.scan = nil
        state.status = scan.missing > 0 and ("Пропущено ячеек: " .. scan.missing) or nil
        table.sort(state.results, function(a, b)
            return a.page < b.page or (a.page == b.page and a.offset < b.offset)
        end)
        report(scan.missing > 0 and "SEARCH_INCOMPLETE" or "SEARCH_COMPLETE")
    else
        state.status = "Загружаю ящики…"
    end
    scan.shown = #scan.results
    renderResults(state)
end

local function retryPage(state, scan, storage, player, controller, database)
    local group = scan.queue[scan.head]
    local remaining = {}
    for _, offset in ipairs(group.offsets) do
        local ok, ready = pcall(readSlot, scan, storage, database, group.page, offset)
        if ok and ready then scan.missing = scan.missing - 1
        else remaining[#remaining + 1] = offset end
    end
    group.offsets = remaining
    if #remaining == 0 or scan.elapsed >= group.deadline then
        scan.head = scan.head + 1
        local nextGroup = scan.queue[scan.head]
        if not nextGroup then return publish(state, scan, true) end
        nextGroup.deadline = scan.elapsed + pageTimeout
    elseif scan.guest and not group.requested and not scan.syncDisabled and state.syncCooldown <= 0 then
        group.requested = true
        local ok, sent = pcall(requestPage, state, scan, storage, player, controller, group.page)
        if not ok or not sent then
            report("PAGE_SYNC_UNAVAILABLE")
            scan.syncDisabled = true
        end
    end
    if scan.shown ~= #scan.results then publish(state, scan, false) end
end

readBatch = function(state, dt)
    local scan = state.scan
    local storage, player, controller = getStorage(state)
    if not valid(storage) or storage:GetAddress() ~= scan.storageAddress
        or player:GetAddress() ~= scan.playerAddress or storage:GetPageNum() ~= scan.pages
        or storage.SlotNumInPage ~= scan.width then
        state.scan = nil
        return renderResults(state, "Палбокс изменился. Повтори поиск")
    end
    if scan.head then
        scan.elapsed = scan.elapsed + dt
        if scan.elapsed >= searchTimeout or os.time() >= scan.expires then return publish(state, scan, true) end
        if scan.elapsed < scan.nextRead then return end
        scan.nextRead = scan.elapsed + retryInterval
    end
    local database = FindFirstOf("PalDatabaseCharacterParameter")
    if not valid(database) then error("Database unavailable") end
    if scan.head then return retryPage(state, scan, storage, player, controller, database) end
    local stop = math.min(scan.index + batchSize, scan.pages * scan.width)
    for index = scan.index, stop - 1 do
        local page, offset = math.floor(index / scan.width), index % scan.width
        local ok, ready = pcall(readSlot, scan, storage, database, page, offset)
        if not ok or not ready then
            local group = scan.queue[#scan.queue]
            if not group or group.page ~= page then
                group = {page = page, offsets = {}}
                scan.queue[#scan.queue + 1] = group
            end
            group.offsets[#group.offsets + 1] = offset
            scan.missing = scan.missing + 1
        end
    end
    scan.index = stop
    if stop < scan.pages * scan.width then return end
    if scan.missing == 0 then return publish(state, scan, true) end
    scan.head, scan.elapsed, scan.nextRead = 1, 0, retryInterval
    scan.expires = os.time() + searchTimeout
    scan.queue[1].deadline = pageTimeout
    publish(state, scan, false)
end

local function startSearch(state)
    if not valid(state.field) or not state.field:HasKeyboardFocus() then return end
    local raw = state.field:GetText():ToString()
    state.scan, state.pending, state.results, state.queryText = nil, nil, {}, raw
    state.status, state.selection = nil, nil
    state.resultPage = 1
    clearHighlight(state)
    if raw == "" then return clearResults(state) end
    local ok, query
    if #raw <= 256 and not raw:find("[%z\1-\31\127]") then ok, query = pcall(normalize, raw) end
    if not ok then return renderResults(state, "Некорректный или слишком длинный запрос") end
    local storage, player = getStorage(state)
    if not valid(storage) or not state.referenceSlot then
        return renderResults(state, "Палбокс недоступен")
    end
    local pages, width = storage:GetPageNum(), storage.SlotNumInPage
    if type(pages) ~= "number" or type(width) ~= "number" or pages % 1 ~= 0 or width % 1 ~= 0
        or pages < 1 or width < 1 or width > 64 or pages * width > 16384 then
        return renderResults(state, "Размер Палбокса не поддерживается")
    end
    local offset = state.referenceOffset or 0
    local reference = state.page >= 0 and state.page < pages and offset < width
        and storage:GetSlot(state.page, offset) or nil
    if not valid(reference) or reference:GetAddress() ~= state.referenceSlot then
        return renderResults(state, "Не удалось подтвердить хранилище")
    end
    local known, authority = pcall(function() return player:HasAuthority() end)
    state.scan = {query = query, pages = pages, width = width, storageAddress = storage:GetAddress(),
        playerAddress = player:GetAddress(), guest = known and authority == false, queue = {}, missing = 0, requests = 0,
        index = 0, results = {}, seen = {}}
    renderResults(state, "Читаю ящики…")
end

local function onResultClick(Context)
    local state = active
    if not state or state.selection or not valid(state.field) then return end
    if not valid(state.screen) or not state.screen:IsVisible() then return end
    if state.field:GetText():ToString() ~= state.queryText then return end
    local widget = Context:get()
    for _, button in ipairs(state.buttons or {}) do
        if same(button.widget, widget) then
            -- Событие приходит от кнопки после завершения щелчка.
            -- UI меняем в последующих Tick, не внутри Slate-обработчика.
            state.selection = {row = button.row, direction = button.direction, settle = 1}
            return
        end
    end
end

finishSelection = function(state)
    local selection = state.selection
    if selection.settle > 0 then
        selection.settle = selection.settle - 1
        return
    end
    state.selection = nil
    if selection.direction then
        state.resultPage = state.resultPage + selection.direction
        return renderResults(state)
    end
    local row = selection.row
    state.scan = nil
    local storage, player = getStorage(state)
    if not valid(storage) or storage:GetAddress() ~= state.resultStorage
        or (state.resultPlayer and player:GetAddress() ~= state.resultPlayer)
        or row.page >= storage:GetPageNum() or row.offset >= storage.SlotNumInPage then
        return renderResults(state, "Палбокс изменился. Повтори поиск")
    end
    local slot = storage:GetSlot(row.page, row.offset)
    if instanceKey(slot) ~= row.key then return renderResults(state, "Ячейка изменилась. Повтори поиск") end
    local list = state.screen.WBP_BoxPalList
    if not valid(list) then return end
    restoreCancel(state)
    clearResults(state)
    if state.page == row.page then return markSlot(state, list, slot) end
    local base = list.WBP_BoxPalListBase
    if not valid(base) then return end
    state.pending = {key = row.key, page = row.page, expires = os.time() + 2}
    base:SetCurrentPage(row.page)
    return
end

local function leaveField(state)
    -- Global storage owns Escape; never close it from the async key observer.
    if state.global then return end
    if not state.cancelCleared and (not valid(state.field) or not state.field:HasKeyboardFocus())
        and #(state.resultWidgets or {}) == 0 then return end
    state.scan = nil
    state.pending = nil
    clearResults(state)
    restoreCancel(state)
    state.screen:FocusToBoxTopSlot()
end

local function keyBind(key, action, failure)
    RegisterKeyBind(key, function()
        if queued then return end
        queued = true
        local expected = active
        local scheduled = pcall(ExecuteInGameThread, function()
            queued = false
            if not expected or active ~= expected then return end
            local ok = pcall(function()
                if hooks[expected.global and globalCloseHook or closeHook] and valid(expected.screen) and expected.screen:IsVisible() then action(expected) end
            end)
            if not ok then
                report(failure .. "_" .. (expected.stage or "CALLBACK"))
                if not pcall(leaveField, expected) then report("FIELD_CLEANUP_FAILED") end
            end
        end)
        if not scheduled then
            queued = false
            report("GAME_THREAD_QUEUE_FAILED")
        end
    end)
end

local attaching = {}
local function attach(path, handler)
    if hooks[path] or attaching[path] then return end
    local ok = pcall(function()
        if not valid(StaticFindObject(path)) then return end
        attaching[path] = true
        RegisterHook(path, handler)
        hooks[path] = true
    end)
    attaching[path] = nil
    if not ok then
        local code = path == pageHook and "PAGE" or path == tickHook and "TICK"
            or path == closeHook and "CLOSE" or path == destructHook and "DESTRUCT"
            or path == clickHook and "CLICK" or "GLOBAL"
        report(code .. "_HOOK_PENDING")
    end
end


local function register()
    attach(globalMenuClass .. ":CanOpenPalDetail", function(Context)
        local ok, blocked = pcall(function()
            local state = active
            return state ~= nil and state.global and valid(state.field)
                and state.field:HasKeyboardFocus()
                and same(findMenu(state.screen), Context:get())
        end)
        if ok and blocked then
            return false
        end
    end)
    attach(globalCloseHook, function(Context)
        if active and same(active.screen, Context:get()) then
            if not pcall(clear, true) then report("GLOBAL_CLEANUP_FAILED") end
        end
    end)
    attach(globalDestructHook, function(Context)
        local ok = pcall(function()
            local menu = Context:get()
            if active and active.global and valid(menu)
                and same(menu.WBP_IngameMenu_PalBoxGlobal, active.screen) then
                clear(true)
            end
        end)
        if not ok then report("GLOBAL_CLEANUP_FAILED") end
    end)
    attach(clickHook, function(Context)
        if not pcall(onResultClick, Context) then report("RESULT_CLICK_FAILED") end
    end)
    attach(closeHook, function(Context)
        local ok = pcall(function()
            if active and same(active.screen, Context:get()) then
                clear()
            end
        end)
        if not ok then report("FIELD_CLEANUP_FAILED") end
    end)
    attach(pageHook, function(...)
        if not pcall(onPage, ...) then report("PAGE_CALLBACK_FAILED") end
    end)
    attach(destructHook, function(Context)
        local ok = pcall(function()
            local menu = Context:get()
            if active and valid(menu) and same(menu.WBP_IngameMenu_PalBox, active.screen) then clear(true) end
        end)
        if not ok then report("FIELD_CLEANUP_FAILED") end
    end)
    attach(tickHook, function(...)
        if not pcall(updateFocus, ...) then report("FIELD_FOCUS_UPDATE_FAILED") end
    end)
end

-- При создании виджета часть функций Blueprint ещё может загружаться.
-- Одна очередь для всех уведомлений. Успешные подписки не повторяем.
local retryFrames = {2, 8, 32, 128}
local retryQueued = false
local function ensureHooks(attempt)
    register()
    local listReady = hooks[pageHook] and hooks[tickHook] and hooks[clickHook]
    if listReady then report("LIST_READY") end
    if listReady and hooks[closeHook] and hooks[destructHook] then
        report("UI_READY")
        return
    end
    if retryQueued or attempt >= #retryFrames then return end
    retryQueued = true
    local ok = pcall(ExecuteInGameThreadAfterFrames, retryFrames[attempt + 1], function()
        retryQueued = false
        ensureHooks(attempt + 1)
    end)
    if not ok then
        retryQueued = false
        report("RETRY_QUEUE_FAILED")
    end
end

local function widgetCreated()
    ensureHooks(0)
end

if not pcall(NotifyOnNewObject, globalScreenClass, widgetCreated) then report("GLOBAL_NOTIFICATION_FAILED") end
if not pcall(NotifyOnNewObject, globalMenuClass, widgetCreated) then report("GLOBAL_MENU_NOTIFICATION_FAILED") end
if not pcall(NotifyOnNewObject, screenClass, widgetCreated) then report("SCREEN_NOTIFICATION_FAILED") end
if not pcall(NotifyOnNewObject, listClass, widgetCreated) then report("LIST_NOTIFICATION_FAILED") end
if not pcall(NotifyOnNewObject, menuClass, widgetCreated) then report("MENU_NOTIFICATION_FAILED") end
if not pcall(NotifyOnNewObject, baseClass, widgetCreated) then report("BASE_NOTIFICATION_FAILED") end
register()
if not pcall(function()
    keyBind(Key.RETURN, startSearch, "SEARCH_FAILED")
    keyBind(Key.ESCAPE, leaveField, "FIELD_EXIT_FAILED")
end) then report("KEY_REGISTRATION_FAILED") end


end
-- END PALBOX
