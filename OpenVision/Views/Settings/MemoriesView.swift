// OpenVision - MemoriesView.swift
// AI memories management (Vietnamese localization, `.sheet(item:)` fix, whitespace-trimmed key validation).

import SwiftUI

private struct MemoryEditorTarget: Identifiable, Equatable {
    let id = UUID()
    let existingKey: String?
    let existingValue: String
}

struct MemoriesView: View {
    @EnvironmentObject var settingsManager: SettingsManager

    @State private var editorTarget: MemoryEditorTarget?
    @State private var showingDeleteConfirmation: Bool = false
    @State private var memoryToDelete: String?

    var body: some View {
        List {
            if settingsManager.settings.memories.isEmpty {
                Section {
                    VStack(spacing: 12) {
                        Image(systemName: "brain")
                            .font(.largeTitle)
                            .foregroundColor(.secondary)

                        Text("Chưa có ghi nhớ nào")
                            .font(.headline)

                        Text("Thêm ghi nhớ để trợ lý AI luôn nhớ ngữ cảnh cá nhân, khối lớp hoặc môn học của bạn.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 32)
                }
            } else {
                Section {
                    ForEach(sortedMemoryKeys, id: \.self) { key in
                        Button {
                            editorTarget = MemoryEditorTarget(
                                existingKey: key,
                                existingValue: settingsManager.settings.memories[key] ?? ""
                            )
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(key)
                                    .font(.subheadline)
                                    .fontWeight(.medium)
                                    .foregroundColor(.primary)

                                Text(settingsManager.settings.memories[key] ?? "")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .lineLimit(2)
                            }
                            .padding(.vertical, 4)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                memoryToDelete = key
                                showingDeleteConfirmation = true
                            } label: {
                                Label("Xoá", systemImage: "trash")
                            }
                        }
                    }
                } header: {
                    Text("Ghi nhớ đã lưu")
                } footer: {
                    Text("\(settingsManager.settings.memories.count) mục ghi nhớ")
                }
            }
        }
        .navigationTitle("Ghi nhớ")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    editorTarget = MemoryEditorTarget(existingKey: nil, existingValue: "")
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Thêm ghi nhớ mới")
            }
        }
        .sheet(item: $editorTarget) { target in
            MemoryEditorView(
                existingKey: target.existingKey,
                existingValue: target.existingValue
            )
        }
        .confirmationDialog(
            "Xoá ghi nhớ",
            isPresented: $showingDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Xoá", role: .destructive) {
                if let key = memoryToDelete {
                    settingsManager.deleteMemory(key: key)
                    settingsManager.saveNow()
                }
            }
            Button("Huỷ", role: .cancel) {}
        } message: {
            if let key = memoryToDelete {
                Text("Bạn có chắc muốn xoá mục '\(key)' không?")
            }
        }
    }

    private var sortedMemoryKeys: [String] {
        settingsManager.settings.memories.keys.sorted()
    }
}

// MARK: - Memory Editor View

struct MemoryEditorView: View {
    @EnvironmentObject var settingsManager: SettingsManager
    @Environment(\.dismiss) private var dismiss

    let existingKey: String?
    let existingValue: String

    @State private var key: String = ""
    @State private var value: String = ""
    @State private var showingDeleteConfirmation: Bool = false

    var isNewMemory: Bool { existingKey == nil }

    private var canSave: Bool {
        !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Mã khoá")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        TextField("vi_du_lop_12", text: $key)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .disabled(!isNewMemory)
                    }
                } header: {
                    Text("Tên mục")
                } footer: {
                    Text("Tên ngắn gọn không dấu (ví dụ: 'khoi_lop', 'mon_hoc', 'ten_nguoi_dung')")
                }

                Section {
                    TextEditor(text: $value)
                        .frame(minHeight: 100)
                } header: {
                    Text("Nội dung")
                } footer: {
                    Text("Thông tin muốn AI luôn ghi nhớ trong mọi lượt giải")
                }

                if !isNewMemory {
                    Section {
                        Button(role: .destructive) {
                            showingDeleteConfirmation = true
                        } label: {
                            HStack {
                                Spacer()
                                Label("Xoá ghi nhớ", systemImage: "trash")
                                Spacer()
                            }
                        }
                    }
                }
            }
            .navigationTitle(isNewMemory ? "Thêm ghi nhớ" : "Sửa ghi nhớ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Lưu") {
                        saveMemory()
                        dismiss()
                    }
                    .disabled(!canSave)
                }

                ToolbarItem(placement: .cancellationAction) {
                    Button("Huỷ") {
                        dismiss()
                    }
                }
            }
            .onAppear {
                key = existingKey ?? ""
                value = existingValue
            }
            .confirmationDialog(
                "Xoá ghi nhớ",
                isPresented: $showingDeleteConfirmation,
                titleVisibility: .visible
            ) {
                Button("Xoá", role: .destructive) {
                    if let existingKey {
                        settingsManager.deleteMemory(key: existingKey)
                        settingsManager.saveNow()
                    }
                    dismiss()
                }
                Button("Huỷ", role: .cancel) {}
            } message: {
                Text("Bạn có chắc muốn xoá ghi nhớ này không?")
            }
        }
    }

    private func saveMemory() {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty, !trimmedValue.isEmpty else { return }

        if let existingKey, existingKey != trimmedKey {
            settingsManager.renameMemory(oldKey: existingKey, newKey: trimmedKey)
        }

        settingsManager.setMemory(key: trimmedKey, value: trimmedValue)
        settingsManager.saveNow()
    }
}

#Preview {
    NavigationStack {
        MemoriesView()
            .environmentObject(SettingsManager.shared)
    }
}
