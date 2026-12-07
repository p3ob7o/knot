#if !os(watchOS)
    import KnotCore
    import SwiftUI

    /// The settings forms (docs/product-spec.md §11). The Watch has no settings: it is a
    /// capture device only.
    public struct SettingsForm: View {
        @Environment(\.knotTheme) private var theme
        #if os(iOS)
            @Environment(\.dynamicTypeSize) private var dynamicTypeSize
        #endif
        let model: SettingsViewModel
        let open: (SettingsRow) -> Void
        let actionButtonSetup: (() -> Void)?
        let recentlyDeletedCount: Int

        /// - Parameter open: opens a row that leads elsewhere: export, recently deleted, about,
        ///   and the Mac's hotkey chooser, which the app shell owns.
        public init(
            _ model: SettingsViewModel, actionButtonSetup: (() -> Void)? = nil, recentlyDeletedCount: Int = 0,
            open: @escaping (SettingsRow) -> Void = { _ in }
        ) {
            self.model = model
            self.open = open
            self.actionButtonSetup = actionButtonSetup
            self.recentlyDeletedCount = recentlyDeletedCount
        }

        public var body: some View {
            Form {
                Section {
                    if let actionButtonSetup {
                        navigationRow(
                            String(localized: "Action Button setup", bundle: .module),
                            action: actionButtonSetup)
                    }
                    ForEach(model.rows.filter { !isDestination($0) }) { row in
                        rowView(row)
                            .disabled(!model.isAvailable && row != .about)
                            .id(row)
                    }
                } footer: {
                    if !model.isAvailable {
                        Text("Settings can’t be read right now.", bundle: .module)
                            .foregroundStyle(theme.colors[.textSecondary])
                    } else if let note = model.lockScreenNote {
                        Text(note)
                            .foregroundStyle(theme.colors[.textSecondary])
                    }
                }
                Section {
                    ForEach(model.rows.filter(isDestination)) { row in
                        rowView(row)
                            .disabled(!model.isAvailable && row != .about)
                    }
                } footer: {
                    if model.saveProblem != nil {
                        Label {
                            Text("That change couldn’t be saved.", bundle: .module)
                                .foregroundStyle(theme.colors[.textSecondary])
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(theme.colors[.attention])
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .task { await model.observeSync() }
        }

        private func isDestination(_ row: SettingsRow) -> Bool {
            row == .about || row == .recentlyDeleted || row == .exportAll
        }

        private func navigationRow(
            _ title: String, showsDisclosure: Bool = true, count: Int = 0, action: @escaping () -> Void
        ) -> some View {
            Button(action: action) {
                HStack {
                    Text(title)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if count > 0 {
                        Text(count, format: .number)
                            .font(theme.type[.body])
                            .monospacedDigit()
                            .foregroundStyle(theme.colors[.textSecondary])
                    }
                    if showsDisclosure {
                        Image(systemName: "chevron.right")
                            .font(theme.type[.stateLine])
                            .foregroundStyle(theme.colors[.textSecondary])
                            .accessibilityHidden(true)
                    }
                }
                .foregroundStyle(theme.colors[.textPrimary])
                #if os(iOS)
                    .frame(maxWidth: .infinity, minHeight: theme.sizes.hitTarget, alignment: .leading)
                #else
                    .frame(maxWidth: .infinity, alignment: .leading)
                #endif
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(title), isEnabled: count > 0)
            .accessibilityValue(Text(count, format: .number), isEnabled: count > 0)
        }

        @ViewBuilder private func rowView(_ row: SettingsRow) -> some View {
            switch row {
            case .appendWindow:
                let minutes = Binding(
                    get: { model.settings.appendWindow.minutes },
                    set: { minutes in Task { await model.setAppendWindow(minutes: minutes) } })
                #if os(iOS)
                    HStack {
                        let layout =
                            dynamicTypeSize.isAccessibilitySize
                            ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
                        layout {
                            Text(row.title)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            appendWindowValue
                        }
                        Stepper(row.title, value: minutes, in: 0...AppendWindow.maximumMinutes)
                            .labelsHidden()
                            .accessibilityValue(Text(model.appendWindowText))
                    }
                #else
                    Stepper(value: minutes, in: 0...AppendWindow.maximumMinutes) {
                        LabeledContent(row.title) { appendWindowValue }
                    }
                #endif
            case .cleanup:
                VStack(alignment: .leading) {
                    Toggle(
                        row.title,
                        isOn: Binding(
                            get: { model.settings.cleanupEnabled },
                            set: { on in Task { await model.setCleanupEnabled(on) } }))
                    if let note = model.cleanupNote {
                        Text(note).font(theme.type[.caption]).foregroundStyle(theme.colors[.textSecondary])
                    }
                }
            case .englishVariant:
                #if os(iOS)
                    LabeledContent {
                        Group {
                            if dynamicTypeSize.isAccessibilitySize {
                                englishPicker(row.title).pickerStyle(.navigationLink)
                            } else {
                                englishPicker(row.title).pickerStyle(.menu)
                            }
                        }
                        .labelsHidden()
                        .accessibilityLabel(Text(row.title))
                        .accessibilityValue(Text(SettingsViewModel.label(of: model.settings.englishVariant)))
                    } label: {
                        // At accessibility sizes the navigation picker supplies its own visible title.
                        Text(row.title)
                            .accessibilityHidden(true)
                            .opacity(dynamicTypeSize.isAccessibilitySize ? 0 : 1)
                            .frame(height: dynamicTypeSize.isAccessibilitySize ? 0 : nil)
                    }
                #else
                    englishPicker(row.title)
                #endif
            case .sync:
                VStack(alignment: .leading) {
                    Toggle(
                        row.title,
                        isOn: Binding(
                            get: { model.settings.syncEnabled ?? false },
                            set: { on in Task { await model.setSyncEnabled(on) } }))
                    SettingsSyncStatusView(model.syncState)
                }
            case .hotkey:
                Button {
                    open(row)
                } label: {
                    LabeledContent(row.title, value: model.hotkeyText)
                }
            case .launchAtLogin:
                Toggle(
                    row.title,
                    isOn: Binding(
                        get: { model.settings.launchAtLogin },
                        set: { on in Task { await model.setLaunchAtLogin(on) } }))
            case .commandLineAccess:
                Toggle(
                    row.title,
                    isOn: Binding(
                        get: { model.settings.commandLineAccess },
                        set: { on in Task { await model.setCommandLineAccess(on) } }))
            case .exportAll, .recentlyDeleted, .about:
                navigationRow(
                    row.title, showsDisclosure: row != .exportAll,
                    count: row == .recentlyDeleted ? recentlyDeletedCount : 0
                ) { open(row) }
            }
        }

        private var appendWindowValue: some View {
            Text(model.appendWindowText)
                .font(theme.type[.body])
                .foregroundStyle(theme.colors[.textSecondary])
                .monospacedDigit()
        }

        private func englishPicker(_ title: String) -> some View {
            Picker(
                title,
                selection: Binding(
                    get: { model.settings.englishVariant.rawValue },
                    set: { raw in Task { await model.setEnglishVariant(EnglishVariant(rawValue: raw)) } })
            ) {
                ForEach(SettingsViewModel.englishVariants, id: \.rawValue) { variant in
                    Text(SettingsViewModel.label(of: variant))
                        .tag(variant.rawValue)
                }
            }
        }
    }

    /// The status below the iCloud sync toggle.
    public struct SettingsSyncStatusView: View {
        @Environment(\.knotTheme) private var theme
        let state: SettingsSyncState

        public init(_ state: SettingsSyncState) {
            self.state = state
        }

        public var body: some View {
            Text(state.label)
                .font(theme.type[.caption])
                .foregroundStyle(theme.colors[.textSecondary])
        }
    }
#endif
