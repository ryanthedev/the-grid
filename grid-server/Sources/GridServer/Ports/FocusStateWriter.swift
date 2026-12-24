//
// FocusStateWriter.swift
// GridServer
//
// Port protocol for recording a focus the grid made itself. Consumers depend
// on this abstraction instead of the concrete StateManager actor, enabling
// test fakes.
//

import Foundation

// AnyObject: consumers hold weak references.
// Sendable: used across actor boundaries (StateManager is an actor).
protocol FocusStateWriter: AnyObject, Sendable {

    // Record windowID as the focused window now, without waiting for the OS
    // focus event (which is dropped while an action suppresses reconciliation,
    // and may never fire at all).
    func setFocusedWindow(_ windowID: UInt32) async

    // Mark spaceID as the active space. Used when focus moves to another
    // display: macOS still reports the source display's space as active.
    func overrideActiveSpace(_ spaceID: UInt64) async
}

extension StateManager: FocusStateWriter {}
