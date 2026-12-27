import SwiftUI

struct AdvancedSettingsView: View {
    @EnvironmentObject var providerManager: ProviderManager
    @EnvironmentObject private var viewModel: SettingsViewModel
    @State private var showClearLogsAlert = false
    @State private var showShareSheet = false
    @State private var sharedLogURL: URL?
    @State private var showShareWarning = false
    @State private var showExportSheet = false
    @State private var exportFileURL: URL?
    @State private var isExporting = false
    @State private var exportError: String?
    @State private var showClearImageCacheAlert = false
    @State private var showDeleteWarning = false
    @State private var showDeleteConfirmation = false
    @State private var deleteError: String?
    @State private var logSize = DebugLogger.shared.logFileSize()

    var body: some View {
        Form {
            Section {
                Toggle(TimeShift.SettingCopy.title, isOn: Binding(
                    get: { viewModel.settings.saveAudioWhenPaused },
                    set: { enabled in Task { await viewModel.updateSaveAudioWhenPaused(enabled) } }
                ))
            } footer: {
                Text(TimeShift.SettingCopy.description)
            }

            // MARK: - Debug Logs
            Section {
                Toggle("Enable Debug Logging", isOn: debugLoggingBinding)

                Button {
                    showShareWarning = true
                } label: {
                    HStack {
                        Label("Share Logs", systemImage: "square.and.arrow.up")
                        Spacer()
                        Text(logSize)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(!FileManager.default.fileExists(atPath: DebugLogger.shared.logFileURL.path))

                Button(role: .destructive) {
                    showClearLogsAlert = true
                } label: {
                    Label("Clear Logs", systemImage: "trash")
                }
                .disabled(!FileManager.default.fileExists(atPath: DebugLogger.shared.logFileURL.path))
            } header: {
                Text("Debug Logs")
            } footer: {
                Text("When enabled, logs record player, CarPlay, call, and Siri events for troubleshooting. Share them via AirDrop, email, or save to Files.")
            }

            Section {
                Button {
                    isExporting = true
                    Task {
                        do {
                            let data = try await DataExportService.exportAll(
                                providerManager: providerManager,
                                persistence: .shared
                            )
                            exportFileURL = try DataExportService.writeExportFile(data)
                            showExportSheet = true
                        } catch {
                            exportError = error.localizedDescription
                        }
                        isExporting = false
                    }
                } label: {
                    HStack {
                        Label("Export My Data", systemImage: "square.and.arrow.up")
                        Spacer()
                        if isExporting {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                }
                .disabled(isExporting)
            } footer: {
                Text("Exports your accounts (without passwords), favorites, loved songs, playlists, groups, and settings as a JSON file.")
            }

            Section {
                Button(role: .destructive) {
                    showClearImageCacheAlert = true
                } label: {
                    Label("Clear Image Cache", systemImage: "photo.on.rectangle.angled")
                }
            } footer: {
                Text("Fixes outdated channel logos and artwork by clearing cached images. Your accounts, favorites, and settings are not affected.")
            }

            Section {
                Button(role: .destructive) {
                    showDeleteWarning = true
                } label: {
                    Label("Delete All My Data", systemImage: "trash")
                }
            } footer: {
                Text("Permanently deletes all app data including accounts, favorites, playlists, downloads, settings, cached images, and logs. This cannot be undone.")
            }
        }
        .navigationTitle("Advanced")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Clear Logs", isPresented: $showClearLogsAlert) {
            Button("Clear", role: .destructive) {
                DebugLogger.shared.clearLogs()
                logSize = DebugLogger.shared.logFileSize()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Delete all debug log files?")
        }
        .alert("Share Debug Logs", isPresented: $showShareWarning) {
            Button("Share") {
                Task {
                    sharedLogURL = await DebugLogger.shared.shareableLogFile()
                    showShareSheet = sharedLogURL != nil
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Log files may contain channel names, server addresses, and connection details. Review the file before sharing publicly.")
        }
        .sheet(isPresented: $showShareSheet) {
            logSize = DebugLogger.shared.logFileSize()
            if let url = sharedLogURL {
                try? FileManager.default.removeItem(at: url)
                sharedLogURL = nil
            }
        } content: {
            if let url = sharedLogURL {
                ShareSheet(activityItems: [url])
                    .presentationDetents([.medium, .large])
            }
        }
        .alert("Clear Image Cache?", isPresented: $showClearImageCacheAlert) {
            Button("Clear", role: .destructive) {
                Task { await ImageCacheService.shared.clearAll() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes all cached channel logos and artwork. They will be re-downloaded as needed.")
        }
        .alert("Delete All Data?", isPresented: $showDeleteWarning) {
            Button("Continue", role: .destructive) {
                showDeleteConfirmation = true
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will permanently erase all your accounts, favorites, loved songs, playlists, downloads, settings, cached images, and logs. This cannot be undone.")
        }
        .alert("Are you sure?", isPresented: $showDeleteConfirmation) {
            Button("Delete Everything", role: .destructive, action: deleteAllData)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This is your last chance. All data will be permanently deleted and the app will reset to its initial state.")
        }
        .messageAlert("Data Not Exported", $exportError)
        // parity-nhb: Android's copy, with its Retry, which runs every step again.
        .alert("Data Not Deleted", isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })) {
            Button("Retry", action: deleteAllData)
            Button("Dismiss", role: .cancel) {}
        } message: {
            Text(deleteError ?? "")
        }
        .sheet(isPresented: $showExportSheet, onDismiss: {
            if let url = exportFileURL {
                try? FileManager.default.removeItem(at: url)
                exportFileURL = nil
            }
        }) {
            if let url = exportFileURL {
                ShareSheet(activityItems: [url])
                    .presentationDetents([.medium, .large])
            }
        }
    }

    private func deleteAllData() {
        Task {
            let deleted = await DataDeletionService.deleteAllData(
                settingsViewModel: viewModel,
                providerManager: providerManager
            )
            await providerManager.loadProviders()
            await providerManager.loadChannels()
            NotificationCenter.default.post(name: .didDeleteAllData, object: nil,
                                            userInfo: deleted ? nil : [DataDeletionService.incompleteKey: true])
            if !deleted { deleteError = "Some of your data could not be deleted. Try again." }
        }
    }

    private var debugLoggingBinding: Binding<Bool> {
        Binding(
            get: { viewModel.settings.debugLoggingEnabled },
            set: { newValue in
                Task { await viewModel.updateDebugLogging(newValue) }
            }
        )
    }
}
