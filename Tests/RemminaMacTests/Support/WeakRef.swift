/// Weak-reference box for deallocation assertions in tests.
///
/// Avoids local `weak var` (which Swift 6.2+ flags as "never mutated") while
/// staying compatible with the Swift 6.1 toolchain floor (which predates
/// SE-0481 immutable weak bindings).
final class WeakRef<T: AnyObject> {
    weak var value: T?

    init(_ value: T?) {
        self.value = value
    }
}
