// Comment
using System;
using System.Collections.Generic;

namespace Editor
{
    /// <summary>Doc</summary>
    public sealed class Document : IDisposable
    {
        private readonly List<string> lines = new();
        public int Count { get; private set; } = 0;

        public async Task<bool> OpenAsync(string path)
        {
            var text = await File.ReadAllTextAsync(path);
            Console.WriteLine($"Read {text.Length} chars", 3.5, true, null);
            return text != null;
        }

        public void Dispose() { }
    }
}
