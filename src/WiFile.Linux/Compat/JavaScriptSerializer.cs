// Stand-in for System.Web.Extensions' JavaScriptSerializer (a .NET Framework-only assembly) so the
// shared engine in src/WiFile/Core compiles unchanged on modern .NET. Behaves the same as far as
// the engine relies on it: objects parse to Dictionary<string, object>, whole numbers to int/long,
// and [ScriptIgnore] properties are left out.
using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;

namespace System.Web.Script.Serialization
{
    [AttributeUsage(AttributeTargets.Property | AttributeTargets.Field)]
    public sealed class ScriptIgnoreAttribute : Attribute { }

    public sealed class JavaScriptSerializer
    {
        public int MaxJsonLength { get; set; }
        public int RecursionLimit { get; set; }

        static readonly JsonSerializerOptions Options = new JsonSerializerOptions
        {
            Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
            PropertyNameCaseInsensitive = true,
            NumberHandling = System.Text.Json.Serialization.JsonNumberHandling.AllowReadingFromString,
            TypeInfoResolver = new DefaultJsonTypeInfoResolver { Modifiers = { DropIgnored } },
        };

        static void DropIgnored(JsonTypeInfo ti)
        {
            if (ti.Kind != JsonTypeInfoKind.Object) return;
            foreach (var p in ti.Properties.ToList())
                if (p.AttributeProvider?.IsDefined(typeof(ScriptIgnoreAttribute), true) == true)
                    ti.Properties.Remove(p);
        }

        public string Serialize(object o) => JsonSerializer.Serialize(o, o?.GetType() ?? typeof(object), Options);

        public T Deserialize<T>(string s)
        {
            if (typeof(T) == typeof(Dictionary<string, object>) || typeof(T) == typeof(object))
            {
                using (var doc = JsonDocument.Parse(s, new JsonDocumentOptions { MaxDepth = 64 }))
                    return (T)Convert(doc.RootElement);
            }
            return JsonSerializer.Deserialize<T>(s, Options);
        }

        static object Convert(JsonElement e)
        {
            switch (e.ValueKind)
            {
                case JsonValueKind.Object:
                    var d = new Dictionary<string, object>();
                    foreach (var p in e.EnumerateObject()) d[p.Name] = Convert(p.Value);
                    return d;
                case JsonValueKind.Array:
                    return e.EnumerateArray().Select(Convert).ToArray();
                case JsonValueKind.String: return e.GetString();
                case JsonValueKind.Number:
                    if (e.TryGetInt32(out var i)) return i;
                    if (e.TryGetInt64(out var l)) return l;
                    if (e.TryGetDecimal(out var m)) return m;
                    return e.GetDouble();
                case JsonValueKind.True: return true;
                case JsonValueKind.False: return false;
                default: return null;
            }
        }
    }
}
