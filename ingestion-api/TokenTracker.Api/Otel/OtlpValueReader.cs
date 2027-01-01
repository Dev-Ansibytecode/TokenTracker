using System.Globalization;
using System.Text.Json;

namespace TokenTracker.Api.Otel;

/// <summary>
/// Reads numbers out of OTLP/JSON, which encodes 64-bit integers as strings
/// per the proto3 JSON mapping but is also commonly emitted with bare numbers.
/// Every read accepts either form and never throws — a datapoint this cannot
/// parse is reported as absent so the caller can skip it, rather than taking
/// down the whole export batch with it.
/// </summary>
internal static class OtlpValueReader
{
    /// <summary>
    /// Reads a JSON number-or-numeric-string as decimal.
    /// </summary>
    /// <returns>True when a finite value was read.</returns>
    public static bool TryReadDecimal(JsonElement? element, out decimal value)
    {
        value = 0m;
        if (element is not { } json)
        {
            return false;
        }

        switch (json.ValueKind)
        {
            case JsonValueKind.Number:
                if (json.TryGetDecimal(out value))
                {
                    return true;
                }

                // Very large/small doubles don't fit decimal. Fall back to
                // double and range-check, so a value that genuinely cannot be
                // stored is skipped rather than silently wrapping.
                if (json.TryGetDouble(out var asDouble) &&
                    double.IsFinite(asDouble) &&
                    asDouble is >= (double)decimal.MinValue and <= (double)decimal.MaxValue)
                {
                    value = (decimal)asDouble;
                    return true;
                }

                return false;

            case JsonValueKind.String:
                var text = json.GetString();
                return !string.IsNullOrWhiteSpace(text) &&
                       decimal.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out value);

            default:
                return false;
        }
    }

    /// <summary>
    /// Renders an OTLP AnyValue as a string for use as an attribute value.
    /// Returns null for absent, empty, or non-scalar values.
    /// </summary>
    public static string? ReadString(Models.Otlp.OtlpAnyValue? value)
    {
        if (value is null)
        {
            return null;
        }

        if (!string.IsNullOrWhiteSpace(value.StringValue))
        {
            return value.StringValue;
        }

        if (value.BoolValue is { } boolValue)
        {
            return boolValue ? "true" : "false";
        }

        if (TryReadDecimal(value.IntValue, out var intValue))
        {
            return intValue.ToString(CultureInfo.InvariantCulture);
        }

        if (TryReadDecimal(value.DoubleValue, out var doubleValue))
        {
            return doubleValue.ToString(CultureInfo.InvariantCulture);
        }

        return null;
    }
}
