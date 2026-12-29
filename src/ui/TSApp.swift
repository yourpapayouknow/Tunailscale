//
//  TSApp.swift
//  TSNativeTailscale
//
//  应用程序纯 Swift 入口
//

import SwiftUI

@main
struct TSApp: App {
    var body: some Scene {
        WindowGroup {
            HomeView().tsthm()
        }
    }
}
