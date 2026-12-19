import SwiftUI

struct ContentView: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        TabView {
            NavigationView { DashboardView() }
                .navigationViewStyle(StackNavigationViewStyle())
                .tabItem { Label("상태", systemImage: "wifi") }

            NavigationView { PermissionsView() }
                .navigationViewStyle(StackNavigationViewStyle())
                .tabItem { Label("권한", systemImage: "checkmark.shield") }

            NavigationView { BroadcastView() }
                .navigationViewStyle(StackNavigationViewStyle())
                .tabItem { Label("방송", systemImage: "dot.radiowaves.left.and.right") }

            NavigationView { RelayView() }
                .navigationViewStyle(StackNavigationViewStyle())
                .tabItem { Label("릴레이", systemImage: "arrow.triangle.2.circlepath") }

            NavigationView { LogsView() }
                .navigationViewStyle(StackNavigationViewStyle())
                .tabItem { Label("로그", systemImage: "list.bullet") }
        }
    }
}
