//
//  Item.swift
//  AlpineNTR
//
//  Created by Jared on 5/8/2025.
//

import Foundation
import SwiftData

@Model
final class Item {
    var timestamp: Date
    
    init(timestamp: Date) {
        self.timestamp = timestamp
    }
}
