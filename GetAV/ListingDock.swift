import SwiftUI

struct CatalogResultsScroll<Content: View>: View {
    @ObservedObject var catalog: Catalog
    var maxWidth: CGFloat = 1040
    @ViewBuilder let content: () -> Content
    @State private var visibleIDs: [URL] = []
    @State private var showingJump = false
    @State private var pageInput = ""

    private var currentPage: Int { catalog.visiblePage(for: visibleIDs) }
    private var targetPage: Int? {
        guard let page = Int(pageInput.trimmingCharacters(in: .whitespacesAndNewlines)),
              page > 0, page <= (catalog.controls?.lastPage ?? Int.max) else { return nil }
        return page
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                content()
                CatalogContinuation(catalog: catalog)
            }
            .padding(18)
            .frame(maxWidth: maxWidth)
            .frame(maxWidth: .infinity)
        }
        .onScrollTargetVisibilityChange(idType: URL.self, threshold: 0.01) { visibleIDs = $0 }
        .toolbar {
            if let controls = catalog.controls, !controls.sorts.isEmpty || controls.pageURL != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if !controls.sorts.isEmpty {
                            Section("排序") {
                                ForEach(controls.sorts) { option in
                                    Button { catalog.sort(by: option) } label: {
                                        if option.name == controls.selectedSort {
                                            Label(option.name, systemImage: "checkmark")
                                        } else {
                                            Text(option.name)
                                        }
                                    }
                                }
                            }
                        }
                        if controls.pageURL != nil {
                            Section {
                                Button {
                                    pageInput = ""
                                    showingJump = true
                                } label: {
                                    Label("跳至页码（当前第 \(currentPage) 页）", systemImage: "number")
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("列表选项")
                }
            }
        }
        .alert("跳至页码", isPresented: $showingJump) {
            TextField("页码", text: $pageInput).keyboardType(.numberPad)
            Button("取消", role: .cancel) {}
            Button("跳转") {
                if let targetPage { catalog.jump(to: targetPage) }
            }
            .disabled(targetPage == nil)
            .keyboardShortcut(.defaultAction)
        } message: {
            if let last = catalog.controls?.lastPage { Text("当前第 \(currentPage) 页，共 \(last) 页") }
            else { Text("当前第 \(currentPage) 页") }
        }
    }
}
