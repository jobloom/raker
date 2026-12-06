// swift-tools-version:6.0
//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift Argument Parser open source project
//
// Copyright (c) 2020 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
//
//===----------------------------------------------------------------------===//

// swift-argument-parser 1.8.2 (6a52f32), kept in Raker's repository so it builds offline. This
// is the package's own manifest with only the ArgumentParser library, which the raker CLI uses,
// and ArgumentParserToolInfo, which it builds on. Its tests, test helpers, examples, tools,
// plugins, documentation and CMake files are left out.

import PackageDescription

// Its warnings are not Raker's to fix; they stay quiet, as when SwiftPM fetched it.
let quiet: [SwiftSetting] = [.unsafeFlags(["-suppress-warnings"])]

var package = Package(
  name: "swift-argument-parser",
  products: [
    .library(
      name: "ArgumentParser",
      targets: ["ArgumentParser"]),
  ],
  dependencies: [],
  targets: [
    // Core Library
    .target(
      name: "ArgumentParser",
      dependencies: ["ArgumentParserToolInfo"],
      swiftSettings: quiet),
    .target(
      name: "ArgumentParserToolInfo",
      swiftSettings: quiet),
  ]
)
