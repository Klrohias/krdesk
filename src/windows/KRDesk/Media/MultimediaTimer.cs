using System.Runtime.InteropServices;

namespace KRDesk.Media;

internal sealed partial class MultimediaTimer : IDisposable
{
    private readonly bool active = TimeBeginPeriod(1) == 0;

    public void Dispose() { if (active) _ = TimeEndPeriod(1); }

    [LibraryImport("winmm.dll", EntryPoint = "timeBeginPeriod")]
    private static partial uint TimeBeginPeriod(uint period);
    [LibraryImport("winmm.dll", EntryPoint = "timeEndPeriod")]
    private static partial uint TimeEndPeriod(uint period);
}
