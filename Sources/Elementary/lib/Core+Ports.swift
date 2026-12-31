internal import ElementaryCore

public struct PortProps {
    /// Identifies the port, so it must be unique in the graph.
    public var name: String

    public init(name: String) {
        self.name = name
    }
}

internal extension PortProps {
    func toCore() -> elemswift.lib.PortProps {
        elemswift.lib.portProps(std.string(name))
    }
}

public extension El {
    /// Turns its child node into a sub-root, meaning that changes to the structure of the child's graph
    /// do not change the identity of the parent graph, which lets you change the child graph without
    /// resetting the state of the parent graph.
    ///
    /// This is very useful if you want to have swappable inputs for a stateful node.
    ///
    /// For example, to create a sequencer with interchangeable clock and reset sources:
    /// ```swift
    /// El.seq2(
    ///     props,
    ///     trigger: El.port(PortProps(name: "unique-clock-port-1"), x: clock),
    ///     reset: El.port(PortProps(name: "unique-reset-port-1"), x: reset)
    /// )
    /// ```
    ///
    /// Without ports, changing the structure of the graph by changing the clock and reset inputs would
    /// change the identity of the seq2 node causing a new one to be constructed (losing the internal state,
    /// including what the current step count is).
    ///
    /// The port must have a name that is globally unique to avoid conflicts with other ports, since the
    /// port's identity is defined by its name. Rendering fails with `.duplicatePort` if two ports have
    /// the same name but different inputs.
    ///
    /// When the child graph of the port changes, it is rendered immediately in the next render sequence
    /// without cross-fading. This can click if the port carries audio.
    /// Cross-fading may be added later, see https://github.com/parkernilson/elementary/issues/13
    ///
    /// - Parameter x: The node this port makes into a sub-root. Port passes the output of x through.
    static func port(_ props: PortProps, x: some ElemNodeConvertible) -> NodeRepr {
        NodeRepr(elemswift.lib.port(props.toCore(), x.toElemNode()))
    }
}
