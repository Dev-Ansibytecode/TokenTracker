using System.Globalization;
using System.Reflection;
using System.Text;

namespace TokenTracker.Api.Csv;

/// <summary>
/// Writes the CSV files behind the dashboard's export endpoints.
/// </summary>
public static class CsvWriter
{
    public static byte[] WriteToBytes<T>(IEnumerable<T> rows)
    {
        var properties = typeof(T).GetProperties(BindingFlags.Public | BindingFlags.Instance);
        var builder = new StringBuilder();

        builder.Append(string.Join(",", properties.Select(p => EscapeCsv(p.Name))));
        builder.Append("\r\n");
        foreach (var row in rows)
        {
            var values = properties.Select(p => EscapeCsv(FormatValue(p.GetValue(row))));
            builder.Append(string.Join(",", values));
            builder.Append("\r\n");
        }

        // The BOM makes Excel read the file as UTF-8.
        var preamble = Encoding.UTF8.GetPreamble();
        var body = Encoding.UTF8.GetBytes(builder.ToString());
        var result = new byte[preamble.Length + body.Length];
        preamble.CopyTo(result, 0);
        body.CopyTo(result, preamble.Length);
        return result;
    }

    // Numbers use the server's culture. Dates are always invariant.
    private static string FormatValue(object? value) => value switch
    {
        null => string.Empty,
        DateTime dt => dt.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture),
        _ => value.ToString() ?? string.Empty
    };

    private static string EscapeCsv(string value)
    {
        if (value.Contains(',') || value.Contains('"') || value.Contains('\n'))
        {
            return "\"" + value.Replace("\"", "\"\"") + "\"";
        }
        return value;
    }
}
