import SwiftUI

/// The Trainer's panel ("Trainer" in the UI — RPGPlayer calls it
/// "Cheat Console"). Tabs: Gold, Battle, Special, Items, Vars.
/// Everything here runs JavaScript against the game's own globals
/// ($gameParty, $gamePlayer, $gameMap, $gameVariables, $dataItems…)
/// in the player's WKWebView — MV and MZ share these APIs, so one
/// panel serves both engines.
///
/// Guarded everywhere: if the game isn't loaded yet (no
/// $gameParty), the panel says so instead of failing silently, and
/// battle actions are disabled unless a battle is actually running.
/// God Mode and No Encounters are deliberately NOT here: vanilla
/// MV/MZ have no flag for either, so a toggle for them would be a
/// dead toggle — and this app does not ship dead toggles.
struct TrainerView: View {
    let game: GameInfo
    /// Evaluate JS in the game's web view; returns the raw result
    /// (a String for the JSON-wrapped calls below).
    var evaluate: (String) async -> Any?

    @Environment(\.dismiss) private var dismiss

    @State private var tab = 0 // 0 Gold, 1 Battle, 2 Special, 3 Items, 4 Vars
    @State private var loaded = false
    @State private var status: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Trainer", selection: $tab) {
                    Text("Gold").tag(0)
                    Text("Battle").tag(1)
                    Text("Special").tag(2)
                    Text("Items").tag(3)
                    Text("Vars").tag(4)
                }
                .pickerStyle(.segmented)
                .padding()

                if !loaded {
                    ContentUnavailableView(
                        "Game not loaded yet",
                        systemImage: "gamecontroller",
                        description: Text("Start or load a game first — the Trainer needs the game's party data, which only exists once you're past the title screen.")
                    )
                } else {
                    Group {
                        switch tab {
                        case 0: GoldTab(evaluate: evaluate, status: $status)
                        case 1: BattleTab(evaluate: evaluate, status: $status)
                        case 2: SpecialTab(game: game, evaluate: evaluate, status: $status)
                        case 3: ItemsTab(evaluate: evaluate, status: $status)
                        default: VarsTab(evaluate: evaluate, status: $status)
                        }
                    }
                }

                if let status {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal)
                        .padding(.bottom, 8)
                }
            }
            .navigationTitle("Trainer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .task { await checkLoaded() }
        }
    }

    /// $gameParty only exists once the game is past the title
    /// screen (new game or loaded save). Checked on open.
    private func checkLoaded() async {
        loaded = await TrainerJS.isLoaded(evaluate: evaluate)
        if !loaded {
            status = "Checked: the game isn't loaded yet."
        }
    }
}

// MARK: - JS helpers

/// Small wrapper around the game's globals. Every call is wrapped
/// in try/catch in JS and returns a JSON string (or an
/// {"__error": ...} object), so a missing global can never crash
/// the panel — it just reports "not available".
enum TrainerJS {
    /// Evaluate a JS expression and parse its JSON-stringified
    /// result into a dictionary. Nil when the game isn't ready or
    /// the call failed.
    static func json(_ expression: String, evaluate: (String) async -> Any?) async -> [String: Any]? {
        let script = """
        (function(){ try { var r = (\(expression)); return JSON.stringify(r === undefined ? null : r); }
        catch (e) { return JSON.stringify({__error: String(e)}); } })()
        """
        guard let result = await evaluate(script) as? String,
              let data = result.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["__error"] == nil else { return nil }
        return obj
    }

    /// Run JS for its side effect. True when it ran without
    /// throwing.
    static func exec(_ statement: String, evaluate: (String) async -> Any?) async -> Bool {
        let script = """
        (function(){ try { \(statement); return 'ok'; }
        catch (e) { return 'err:' + String(e); } })()
        """
        guard let result = await evaluate(script) as? String else { return false }
        return result == "ok"
    }

    static func isLoaded(evaluate: (String) async -> Any?) async -> Bool {
        let result = await json(
            "typeof $gameParty !== 'undefined' && !!$gameParty && typeof $gameParty.gold === 'function' ? {v: true} : {v: false}",
            evaluate: evaluate
        )
        return (result?["v"] as? Bool) == true
    }

    static func inBattle(evaluate: (String) async -> Any?) async -> Bool {
        let result = await json(
            "typeof $gameParty !== 'undefined' && $gameParty.inBattle ? {v: $gameParty.inBattle()} : {v: false}",
            evaluate: evaluate
        )
        return (result?["v"] as? Bool) == true
    }

    /// JSON-encode a Swift string as a JS string literal (for var
    /// values and other user text) — never interpolate raw text
    /// into JS.
    static func jsString(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let text = String(data: data, encoding: .utf8) else { return "\"\"" }
        // data is ["value"] — unwrap the array brackets.
        return String(text.dropFirst().dropLast())
    }
}

// MARK: - Gold

private struct GoldTab: View {
    var evaluate: (String) async -> Any?
    @Binding var status: String?

    @State private var gold: Int?
    @State private var amountText = ""
    @State private var isWorking = false

    var body: some View {
        List {
            Section {
                HStack {
                    Text("Current gold")
                    Spacer()
                    if let gold {
                        Text("\(gold)")
                            .font(.headline)
                    } else {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                Button("Refresh") { Task { await load() } }
                    .disabled(isWorking)
            }
            Section("Quick Add") {
                HStack(spacing: 12) {
                    ForEach([1000, 10000, 100000], id: \.self) { amount in
                        Button("+\(amount / 1000)K") { Task { await add(amount) } }
                            .buttonStyle(.bordered)
                            .disabled(isWorking)
                    }
                }
            }
            Section {
                HStack {
                    TextField("Amount", text: $amountText)
                        .keyboardType(.numberPad)
                        .textFieldStyle(.roundedBorder)
                    Button("Set") { Task { await setGold() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(isWorking || Int(amountText) == nil)
                }
            } header: {
                Text("Set Gold")
            } footer: {
                Text("Set Gold adds or removes the difference, so it works from any current amount.")
            }
        }
        .task { await load() }
    }

    private func load() async {
        if let result = await TrainerJS.json("{v: $gameParty.gold()}", evaluate: evaluate),
           let value = result["v"] as? Int {
            gold = value
        }
    }

    private func add(_ amount: Int) async {
        isWorking = true
        if await TrainerJS.exec("$gameParty.gainGold(\(amount))", evaluate: evaluate) {
            status = "Added \(amount) gold."
            await load()
        } else {
            status = "Couldn't add gold — the game may not be loaded."
        }
        isWorking = false
    }

    private func setGold() async {
        guard let target = Int(amountText) else { return }
        isWorking = true
        let ok = await TrainerJS.exec("$gameParty.gainGold(\(target) - $gameParty.gold())", evaluate: evaluate)
        if ok {
            status = "Gold set to \(target)."
            await load()
        } else {
            status = "Couldn't set gold — the game may not be loaded."
        }
        isWorking = false
    }
}

// MARK: - Battle

private struct BattleTab: View {
    var evaluate: (String) async -> Any?
    @Binding var status: String?

    @State private var battling = false
    @State private var isWorking = false

    var body: some View {
        List {
            Section {
                HStack {
                    Text("In battle")
                    Spacer()
                    Text(battling ? "Yes" : "No")
                        .font(.headline)
                        .foregroundStyle(battling ? .green : .secondary)
                }
                Button("Refresh") { Task { await check() } }
                    .disabled(isWorking)
            }
            Section {
                Button("Full Heal") { Task { await heal() } }
                    .disabled(isWorking)
            } header: {
                Text("Recovery")
            } footer: {
                Text("Restores the whole party's HP and MP and clears states. Works any time the game is loaded.")
            }
            Section {
                Button("Instant Win") { Task { await instantWin() } }
                    .disabled(isWorking || !battling)
                Button("Instant Defeat") { Task { await instantDefeat() } }
                    .disabled(isWorking || !battling)
                Button("1 HP Mode") { Task { await oneHP() } }
                    .disabled(isWorking || !battling)
            } header: {
                Text("Battle")
            } footer: {
                Text("Instant Win defeats every enemy on the field, so the engine's own victory check fires. Instant Defeat does the same to the party. Only available while a battle is running.")
            }
        }
        .task { await check() }
    }

    private func check() async {
        battling = await TrainerJS.inBattle(evaluate: evaluate)
    }

    private func heal() async {
        isWorking = true
        let ok = await TrainerJS.exec(
            "$gameParty.members().forEach(function(m){ m.recoverAll(); })",
            evaluate: evaluate
        )
        status = ok ? "Party fully healed." : "Couldn't heal — the game may not be loaded."
        isWorking = false
    }

    private func instantWin() async {
        isWorking = true
        let ok = await TrainerJS.exec(
            "$gameTroop.members().forEach(function(e){ if (e.isAlive()) e.addState(e.deathStateId()); })",
            evaluate: evaluate
        )
        status = ok ? "All enemies defeated — the victory check will fire." : "Couldn't end the battle."
        isWorking = false
    }

    private func instantDefeat() async {
        isWorking = true
        let ok = await TrainerJS.exec(
            "$gameParty.members().forEach(function(m){ if (m.isAlive()) m.addState(m.deathStateId()); })",
            evaluate: evaluate
        )
        status = ok ? "Party defeated." : "Couldn't end the battle."
        isWorking = false
    }

    private func oneHP() async {
        isWorking = true
        let ok = await TrainerJS.exec(
            "$gameParty.members().forEach(function(m){ m.setHp(1); })",
            evaluate: evaluate
        )
        status = ok ? "Everyone is at 1 HP." : "Couldn't set HP."
        isWorking = false
    }
}

// MARK: - Special

private struct SpecialTab: View {
    let game: GameInfo
    var evaluate: (String) async -> Any?
    @Binding var status: String?

    @State private var speedIndex = 0 // 0=1x, 1=2x, 2=3x, 3=4x
    @State private var mapId = ""
    @State private var x = ""
    @State private var y = ""
    @State private var savedPosText = "No saved position yet."
    @State private var isWorking = false

    /// The engine's move speed is 1–6 (default 4). 1x/2x/3x/4x
    /// map to 4/5/6/6 — 4x caps at the engine's max speed.
    private var speedValue: Int { [4, 5, 6, 6][speedIndex] }

    var body: some View {
        List {
            Section {
                Picker("Speed", selection: $speedIndex) {
                    Text("1x").tag(0)
                    Text("2x").tag(1)
                    Text("3x").tag(2)
                    Text("4x").tag(3)
                }
                .pickerStyle(.segmented)
                .disabled(isWorking)
                .onChange(of: speedIndex) { _, _ in
                    Task { await applySpeed() }
                }
            } header: {
                Text("Movement Speed")
            } footer: {
                Text("4x caps at the engine's maximum speed (6) — the game can't move faster than that.")
            }
            Section {
                HStack(spacing: 8) {
                    TextField("Map", text: $mapId)
                        .keyboardType(.numberPad)
                        .textFieldStyle(.roundedBorder)
                    TextField("X", text: $x)
                        .keyboardType(.numberPad)
                        .textFieldStyle(.roundedBorder)
                    TextField("Y", text: $y)
                        .keyboardType(.numberPad)
                        .textFieldStyle(.roundedBorder)
                }
                Button("Teleport") { Task { await teleport() } }
                    .disabled(isWorking || Int(mapId) == nil || Int(x) == nil || Int(y) == nil)
                Button("Use Current Position") { Task { await readPosition() } }
                    .disabled(isWorking)
            } header: {
                Text("Teleport")
            } footer: {
                Text("Transfers the player to a map ID at X/Y. Use Current Position to fill in where you are now.")
            }
            Section {
                Text(savedPosText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("Save Pos") { Task { await savePos() } }
                    .disabled(isWorking)
                Button("Load Pos") { Task { await loadPos() } }
                    .disabled(isWorking)
            } header: {
                Text("Saved Position")
            } footer: {
                Text("Save Pos remembers where you are; Load Pos teleports you back there.")
            }
        }
        .task {
            await readSpeed()
            await readPosition()
            refreshSavedPos()
        }
    }

    private func refreshSavedPos() {
        if let pos = SaveStore.savedPosition(for: game) {
            savedPosText = "Map \(pos.mapId) at (\(pos.x), \(pos.y))"
        } else {
            savedPosText = "No saved position yet."
        }
    }

    private func readSpeed() async {
        if let result = await TrainerJS.json("{v: $gamePlayer.moveSpeed()}", evaluate: evaluate),
           let value = result["v"] as? Int {
            speedIndex = value <= 4 ? 0 : value == 5 ? 1 : 2
        }
    }

    private func applySpeed() async {
        isWorking = true
        let ok = await TrainerJS.exec("$gamePlayer.setMoveSpeed(\(speedValue))", evaluate: evaluate)
        status = ok ? "Move speed set." : "Couldn't set move speed."
        isWorking = false
    }

    private func readPosition() async {
        if let result = await TrainerJS.json(
            "{map: $gameMap.mapId(), x: $gamePlayer.x, y: $gamePlayer.y}",
            evaluate: evaluate
        ) {
            if let map = result["map"] as? Int { mapId = "\(map)" }
            if let px = result["x"] as? Int { x = "\(px)" }
            if let py = result["y"] as? Int { y = "\(py)" }
        }
    }

    private func teleport() async {
        guard let map = Int(mapId), let px = Int(x), let py = Int(y) else { return }
        isWorking = true
        let ok = await TrainerJS.exec(
            "$gamePlayer.reserveTransfer(\(map), \(px), \(py), 0, 0)",
            evaluate: evaluate
        )
        status = ok ? "Teleporting to map \(map) (\(px), \(py))." : "Couldn't teleport."
        isWorking = false
    }

    private func savePos() async {
        guard let result = await TrainerJS.json(
            "{map: $gameMap.mapId(), x: $gamePlayer.x, y: $gamePlayer.y}",
            evaluate: evaluate
        ),
        let map = result["map"] as? Int,
        let px = result["x"] as? Int,
        let py = result["y"] as? Int else {
            status = "Couldn't read the current position."
            return
        }
        SaveStore.savePosition(mapId: map, x: px, y: py, for: game)
        refreshSavedPos()
        status = "Position saved."
    }

    private func loadPos() async {
        guard let pos = SaveStore.savedPosition(for: game) else {
            status = "No saved position yet — use Save Pos first."
            return
        }
        isWorking = true
        let ok = await TrainerJS.exec(
            "$gamePlayer.reserveTransfer(\(pos.mapId), \(pos.x), \(pos.y), 0, 0)",
            evaluate: evaluate
        )
        status = ok ? "Teleporting back to map \(pos.mapId) (\(pos.x), \(pos.y))." : "Couldn't teleport."
        isWorking = false
    }
}

// MARK: - Items

private struct ItemsTab: View {
    var evaluate: (String) async -> Any?
    @Binding var status: String?

    @State private var sections: [ItemSection] = []
    @State private var isWorking = false

    private struct ItemSection: Identifiable {
        let title: String
        let items: [ItemRow]
        var id: String { title }
    }

    private struct ItemRow: Identifiable {
        let id: Int
        let name: String
        let count: Int
        /// "$dataItems", "$dataWeapons" or "$dataArmors".
        let database: String
    }

    var body: some View {
        List {
            if sections.isEmpty {
                Text("No items in the party yet — pick something up in the game, then come back here.")
                    .foregroundStyle(.secondary)
            }
            ForEach(sections) { section in
                Section(section.title) {
                    ForEach(section.items) { item in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name)
                                    .font(.subheadline)
                                Text("×\(item.count)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("+1") { Task { await add(item, amount: 1) } }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(isWorking)
                            Button("+10") { Task { await add(item, amount: 10) } }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(isWorking)
                        }
                    }
                }
            }
            Section {
                Button("Refresh") { Task { await load() } }
                    .disabled(isWorking)
            }
        }
        .task { await load() }
    }

    private func load() async {
        let script = """
        {items: Object.keys($gameParty._items).map(function(id){
            var it = $dataItems[id];
            return it ? {id: +id, name: it.name, count: $gameParty._items[id], db: '$dataItems'} : null;
          }).filter(Boolean),
          weapons: Object.keys($gameParty._weapons).map(function(id){
            var it = $dataWeapons[id];
            return it ? {id: +id, name: it.name, count: $gameParty._weapons[id], db: '$dataWeapons'} : null;
          }).filter(Boolean),
          armors: Object.keys($gameParty._armors).map(function(id){
            var it = $dataArmors[id];
            return it ? {id: +id, name: it.name, count: $gameParty._armors[id], db: '$dataArmors'} : null;
          }).filter(Boolean)}
        """
        guard let result = await TrainerJS.json(script, evaluate: evaluate) else {
            status = "Couldn't read the party's items."
            return
        }
        func rows(for key: String) -> [ItemRow] {
            guard let list = result[key] as? [[String: Any]] else { return [] }
            return list.compactMap { dict in
                guard let id = dict["id"] as? Int,
                      let name = dict["name"] as? String,
                      let count = dict["count"] as? Int,
                      let db = dict["db"] as? String else { return nil }
                return ItemRow(id: id, name: name, count: count, database: db)
            }
        }
        var out: [ItemSection] = []
        let items = rows(for: "items")
        if !items.isEmpty { out.append(ItemSection(title: "Items", items: items)) }
        let weapons = rows(for: "weapons")
        if !weapons.isEmpty { out.append(ItemSection(title: "Weapons", items: weapons)) }
        let armors = rows(for: "armors")
        if !armors.isEmpty { out.append(ItemSection(title: "Armor", items: armors)) }
        sections = out
    }

    private func add(_ item: ItemRow, amount: Int) async {
        isWorking = true
        let ok = await TrainerJS.exec(
            "$gameParty.gainItem(\(item.database)[\(item.id)], \(amount))",
            evaluate: evaluate
        )
        if ok {
            status = "Added \(amount)× \(item.name)."
            await load()
        } else {
            status = "Couldn't add that item."
        }
        isWorking = false
    }
}

// MARK: - Vars

private struct VarsTab: View {
    var evaluate: (String) async -> Any?
    @Binding var status: String?

    @State private var vars: [VarRow] = []
    @State private var searchText = ""
    @State private var editing: VarRow?
    @State private var editText = ""
    @State private var isWorking = false

    private struct VarRow: Identifiable, Equatable {
        let id: Int
        /// The value as the game stores it, shown as text.
        let valueText: String
    }

    private var filteredVars: [VarRow] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return vars }
        let needle = query.lowercased()
        return vars.filter {
            "\($0.id)".contains(needle) || $0.valueText.lowercased().contains(needle)
        }
    }

    var body: some View {
        List {
            Section {
                TextField("Search by ID or value", text: $searchText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            Section {
                if vars.isEmpty {
                    Text("No set variables found in the first 300 — variables only appear here once the game has written to them.")
                        .foregroundStyle(.secondary)
                }
                ForEach(filteredVars) { row in
                    Button {
                        editing = row
                        editText = row.valueText
                    } label: {
                        HStack {
                            Text("#\(row.id)")
                                .font(.subheadline.weight(.semibold))
                                .frame(width: 56, alignment: .leading)
                            Text(row.valueText)
                                .font(.subheadline)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            } footer: {
                Text("Tap a variable to change its value. Only the first 300 set variables are shown.")
            }
            Section {
                Button("Refresh") { Task { await load() } }
                    .disabled(isWorking)
            }
        }
        .task { await load() }
        .alert("Set Variable #\(editing?.id ?? 0)", isPresented: Binding(
            get: { editing != nil },
            set: { if !$0 { editing = nil } }
        )) {
            TextField("Value", text: $editText)
                .keyboardType(.default)
            Button("Set") { Task { await setEdited() } }
            Button("Cancel", role: .cancel) { editing = nil }
        } message: {
            Text("Numbers are set as numbers; anything else is set as text.")
        }
    }

    private func load() async {
        let script = """
        {vars: $gameVariables._data.map(function(v, i){
            return {id: i, value: (v === null || v === undefined) ? null : v};
          }).filter(function(e){ return e.id > 0 && e.value !== null; }).slice(0, 300)}
        """
        guard let result = await TrainerJS.json(script, evaluate: evaluate),
              let list = result["vars"] as? [[String: Any]] else {
            status = "Couldn't read the game's variables."
            return
        }
        vars = list.compactMap { dict in
            guard let id = dict["id"] as? Int,
                  let value = dict["value"] else { return nil }
            return VarRow(id: id, valueText: displayText(for: value))
        }
    }

    /// Short text for a variable value: numbers and strings as-is,
    /// objects/arrays as compact JSON, truncated.
    private func displayText(for value: Any) -> String {
        if let number = value as? NSNumber {
            return number.stringValue
        }
        if let text = value as? String { return text }
        if let data = try? JSONSerialization.data(withJSONObject: value, options: []),
           let text = String(data: data, encoding: .utf8) {
            return String(text.prefix(40))
        }
        return String(describing: value).prefix(40).description
    }

    private func setEdited() async {
        guard let row = editing else { return }
        let text = editText.trimmingCharacters(in: .whitespacesAndNewlines)
        editing = nil
        isWorking = true
        let literal: String
        if let number = Double(text) {
            // Whole numbers stay whole (1, not 1.0) so the game
            // sees the value it expects.
            literal = number.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(number))" : "\(number)"
        } else {
            literal = TrainerJS.jsString(text)
        }
        let ok = await TrainerJS.exec("$gameVariables.setValue(\(row.id), \(literal))", evaluate: evaluate)
        if ok {
            status = "Variable #\(row.id) set to \(text)."
            await load()
        } else {
            status = "Couldn't set variable #\(row.id)."
        }
        isWorking = false
    }
}
