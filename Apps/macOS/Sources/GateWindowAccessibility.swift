#if DEBUG
    import AppKit

    @MainActor
    enum GateWindowAccessibility {
        enum Match {
            case identifier(String)
            case text(String)

            @MainActor fileprivate func matches(_ object: NSObject) -> Bool {
                switch self {
                case .identifier(let identifier):
                    (attribute("accessibilityIdentifier", on: object) as? String) == identifier
                case .text(let text):
                    ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"].contains {
                        (attribute($0, on: object) as? String)?.contains(text) == true
                    }
                }
            }
        }

        static func scan(_ window: NSWindow, for match: Match) -> (found: Bool, visitedCount: Int) {
            // Keep discovered objects alive so AppKit cannot reuse their identities during a scan.
            var objects: [NSObject] = [window]
            var visited: Set<ObjectIdentifier> = [ObjectIdentifier(window)]
            func append(_ children: [Any]) {
                for case let child as NSObject in children {
                    if visited.insert(ObjectIdentifier(child)).inserted { objects.append(child) }
                }
            }

            if let content = window.contentView { append([content]) }
            var index = 0
            while index < objects.count {
                let object = objects[index]
                index += 1
                if match.matches(object), isVisible(object, in: window) { return (true, index) }
                // Ask for the untyped array. Swift's typed getters can trap on private AppKit proxies.
                if let children = attribute("accessibilityChildren", on: object) as? [Any] {
                    append(children)
                }
                if let view = object as? NSView { append(view.subviews) }
                if let table = object as? NSTableView {
                    for row in 0..<table.numberOfRows {
                        if let view = table.rowView(atRow: row, makeIfNecessary: false) { append([view]) }
                    }
                }
            }
            return (false, index)
        }

        private static func attribute(_ name: String, on object: NSObject) -> Any? {
            let selector = NSSelectorFromString(name)
            guard object.responds(to: selector) else { return nil }
            return object.perform(selector)?.takeUnretainedValue()
        }

        private static func isVisible(_ object: NSObject, in window: NSWindow) -> Bool {
            var frame = accessibilityFrame(of: object)
            if let view = object as? NSView {
                guard view.window === window, !view.isHiddenOrHasHiddenAncestor else { return false }
                let visible = view.bounds.intersection(view.visibleRect)
                guard !visible.isEmpty else { return false }
                let visibleFrame = window.convertToScreen(view.convert(visible, to: nil))
                frame = frame.isEmpty ? visibleFrame : frame.intersection(visibleFrame)
            }
            let overlap = frame.intersection(window.frame)
            return !overlap.isNull && overlap.width > 0 && overlap.height > 0
        }

        private static func accessibilityFrame(of object: NSObject) -> NSRect {
            if let element = object as? any NSAccessibilityProtocol { return element.accessibilityFrame() }
            if let element = object as? any NSAccessibilityElementProtocol { return element.accessibilityFrame() }
            let selector = NSSelectorFromString("accessibilityFrame")
            guard object.responds(to: selector), let implementation = object.method(for: selector) else { return .zero }
            // The getter returns a struct, so perform(_:), which expects an object, cannot call it.
            typealias FrameGetter = @convention(c) (NSObject, Selector) -> NSRect
            return unsafeBitCast(implementation, to: FrameGetter.self)(object, selector)
        }
    }
#endif
