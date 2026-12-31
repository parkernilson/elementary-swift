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
    /// Passes `x` through without delay, and lets it be replaced without resetting the nodes after it.
    ///
    /// A node's identity normally includes its inputs, so a new input makes a new node with fresh
    /// state. A port is identified only by its name. For example, this keeps its count when `clock`
    /// is replaced by another node:
    /// ```swift
    /// El.counter(gate: El.port(PortProps(name: "clock"), x: clock))
    /// ```
    ///
    /// A new input is heard at once, without a crossfade, which can click if it's audio.
    ///
    /// Rendering returns `.duplicatePort`, and changes nothing, if two ports have the same name
    /// but different inputs. A feedback loop still needs a `tapIn` and `tapOut`.
    static func port(_ props: PortProps, x: some ElemNodeConvertible) -> NodeRepr {
        NodeRepr(elemswift.lib.port(props.toCore(), x.toElemNode()))
    }
}
