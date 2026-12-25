"""Turns generated values into text for failure reports."""

from std.builtin.rebind import downcast
from std.collections import Set


def counted(count: Int, noun: String, plural: String = "") -> String:
    """Write a count with its noun: "1 step", "2 steps".

    Args:
        count:  How many.
        noun:   What, in the singular.
        plural: The plural; ``noun`` with an "s" if omitted.

    Returns:
        The text.
    """
    if count == 1:
        return "1 " + noun
    return String(count, " ", plural if plural else noun + "s")


trait _ShowsItself:
    """Marks standard containers whose elements may not be ``Writable``."""

    def _show(self) -> String:
        ...


__extension List(_ShowsItself):
    def _show(self) -> String:
        var out = String("[")
        for i in range(len(self)):
            if i > 0:
                out += ", "
            out += show_value(self[i])
        return out + "]"


__extension Optional(_ShowsItself):
    def _show(self) -> String:
        return show_value(self.value()) if self else String("None")


__extension Tuple(_ShowsItself):
    def _show(self) -> String:
        var out = String("(")
        comptime for i in range(Self.Ts.length):
            comptime if i > 0:
                out += ", "
            out += show_value(self[i])
        return out + (",)" if Self.Ts.length == 1 else ")")


__extension Set(_ShowsItself):
    def _show(self) -> String:
        var out = String("{")
        for item in self:
            if out.byte_length() > 1:
                out += ", "
            out += show_value(item)
        return out + "}"


__extension Dict(_ShowsItself):
    def _show(self) -> String:
        var out = String("{")
        for item in self.items():
            if out.byte_length() > 1:
                out += ", "
            out += String(show_value(item.key), ": ", show_value(item.value))
        return out + "}"


def show_value[T: AnyType](value: T) -> String:
    """Describe a value, field by field if it has no text form of its own.

    Parameters:
        T: Type of the value.

    Args:
        value: What to describe.

    Returns:
        Text close to the code that would build the value. Strings are quoted
        and escaped.
    """
    comptime if T == String:
        return repr(rebind[String](value))
    elif conforms_to(T, _ShowsItself):
        return rebind[downcast[T, _ShowsItself]](value)._show()
    elif conforms_to(T, Writable):
        return String(rebind[downcast[T, Writable]](value))
    elif reflect[T].is_struct():
        comptime names = reflect[T].field_names()
        var out = String(reflect[T].base_name(), "(")
        comptime for i in range(reflect[T].field_count()):
            comptime if i > 0:
                out += ", "
            comptime name = names[i]
            out += String(name, "=", show_value(reflect[T].field_ref[i](value)))
        return out + ")"
    else:
        return "<value>"
