using System;
using System.Buffers.Binary;
using System.Drawing;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;
using NAudio.CoreAudioApi;
using NAudio.CoreAudioApi.Interfaces;
using NAudio.Wave;

namespace AirWaveSender;

static class Program
{
    [STAThread]
    static void Main(string[] args)
    {
        string? manualHost = null;
        for (int i = 0; i < args.Length - 1; i++)
        {
            if (args[i] == "--host") manualHost = args[i + 1];
        }

        ApplicationConfiguration.Initialize();
        Application.Run(new TrayAppContext(manualHost));
    }
}

sealed class TrayAppContext : ApplicationContext, IMMNotificationClient
{
    private const int DiscoveryPort = 59101;
    private const int DefaultAudioPort = 59100;
    private const int FramesPerPacket = 240; // ~5 ms @ 48 kHz (960 bytes Int16 stereo, MTU-safe)
    private static readonly Guid SubtypeIeeeFloat = new("00000003-0000-0010-8000-00aa00389b71");

    private readonly NotifyIcon _tray;
    private readonly ToolStripMenuItem _statusItem;
    private readonly ToolStripMenuItem _toggleItem;
    private readonly MMDeviceEnumerator _enumerator = new();
    private readonly UdpClient _udp = new();
    private readonly object _captureLock = new();

    private WasapiLoopbackCapture? _capture;
    private IPEndPoint? _targetEndpoint;
    private string _targetName = "Searching for AirWave on Mac…";
    private bool _streamingEnabled = true;
    private uint _seq = 0;
    private readonly CancellationTokenSource _cts = new();

    // Scratch buffer for packetizing arbitrary WASAPI callback sizes into clean 240-frame UDP datagrams
    private readonly byte[] _pendingPcm = new byte[FramesPerPacket * 4];
    private int _pendingBytes = 0;
    private readonly byte[] _packetBuf = new byte[16 + FramesPerPacket * 4];

    public TrayAppContext(string? manualHost)
    {
        _statusItem = new ToolStripMenuItem(_targetName) { Enabled = false };
        _toggleItem = new ToolStripMenuItem("Pause Streaming", null, (_, _) => ToggleStreaming());

        var menu = new ContextMenuStrip();
        menu.Items.Add(_statusItem);
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(_toggleItem);
        menu.Items.Add(new ToolStripMenuItem("Re-discover Mac", null, (_, _) =>
        {
            _targetEndpoint = null;
            UpdateStatus("Searching for AirWave on Mac…");
        }));
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(new ToolStripMenuItem("Quit", null, (_, _) => ExitApp()));

        _tray = new NotifyIcon
        {
            Icon = SystemIcons.Application,
            Text = "AirWave Sender",
            ContextMenuStrip = menu,
            Visible = true
        };

        _enumerator.RegisterEndpointNotificationCallback(this);

        if (!string.IsNullOrWhiteSpace(manualHost) && IPAddress.TryParse(manualHost, out var ip))
        {
            _targetEndpoint = new IPEndPoint(ip, DefaultAudioPort);
            _targetName = $"Connected: {ip}:{DefaultAudioPort}";
            UpdateStatus(_targetName);
        }
        else
        {
            Task.Run(() => DiscoveryLoopAsync(_cts.Token));
        }

        StartCapture();
    }

    private void ToggleStreaming()
    {
        _streamingEnabled = !_streamingEnabled;
        _toggleItem.Text = _streamingEnabled ? "Pause Streaming" : "Resume Streaming";
        if (_streamingEnabled)
        {
            StartCapture();
        }
        else
        {
            StopCapture();
            UpdateStatus("Paused");
        }
    }

    private void UpdateStatus(string text)
    {
        if (_tray.ContextMenuStrip?.InvokeRequired == true)
        {
            _tray.ContextMenuStrip.BeginInvoke(() =>
            {
                _statusItem.Text = text;
                _tray.Text = text.Length > 63 ? text[..63] : text;
            });
        }
        else
        {
            _statusItem.Text = text;
            _tray.Text = text.Length > 63 ? text[..63] : text;
        }
    }

    private async Task DiscoveryLoopAsync(CancellationToken ct)
    {
        using var disc = new UdpClient { EnableBroadcast = true };
        disc.Client.ReceiveTimeout = 1000;
        var broadcastEp = new IPEndPoint(IPAddress.Broadcast, DiscoveryPort);
        var ping = Encoding.UTF8.GetBytes("AIRWAVE_DISCOVER");

        while (!ct.IsCancellationRequested)
        {
            if (_targetEndpoint == null)
            {
                try
                {
                    await disc.SendAsync(ping, ping.Length, broadcastEp);
                    var recvTask = disc.ReceiveAsync(ct).AsTask();
                    if (await Task.WhenAny(recvTask, Task.Delay(1500, ct)) == recvTask)
                    {
                        var res = await recvTask;
                        var json = Encoding.UTF8.GetString(res.Buffer);
                        using var doc = JsonDocument.Parse(json);
                        var name = doc.RootElement.TryGetProperty("name", out var n) ? n.GetString() ?? "AirWave Mac" : "AirWave Mac";
                        var port = doc.RootElement.TryGetProperty("port", out var p) ? p.GetInt32() : DefaultAudioPort;
                        _targetEndpoint = new IPEndPoint(res.RemoteEndPoint.Address, port);
                        _targetName = $"Streaming -> {name} ({res.RemoteEndPoint.Address})";
                        UpdateStatus(_targetName);
                    }
                }
                catch
                {
                    // Retry on next tick
                }
            }
            try { await Task.Delay(2000, ct); } catch { break; }
        }
    }

    private void StartCapture()
    {
        lock (_captureLock)
        {
            StopCaptureLocked();
            if (!_streamingEnabled) return;
            try
            {
                var cap = new WasapiLoopbackCapture();
                cap.DataAvailable += OnAudioDataAvailable;
                cap.RecordingStopped += (_, _) =>
                {
                    if (_streamingEnabled && !_cts.IsCancellationRequested)
                    {
                        Task.Delay(400).ContinueWith(_ => StartCapture());
                    }
                };
                _pendingBytes = 0;
                cap.StartRecording();
                _capture = cap;
            }
            catch (Exception ex)
            {
                UpdateStatus($"Capture error: {ex.Message}");
            }
        }
    }

    private void StopCapture()
    {
        lock (_captureLock) { StopCaptureLocked(); }
    }

    private void StopCaptureLocked()
    {
        if (_capture != null)
        {
            try
            {
                _capture.DataAvailable -= OnAudioDataAvailable;
                _capture.StopRecording();
                _capture.Dispose();
            }
            catch { }
            _capture = null;
        }
    }

    private void OnAudioDataAvailable(object? sender, WaveInEventArgs e)
    {
        var ep = _targetEndpoint;
        var cap = _capture;
        if (!_streamingEnabled || ep == null || cap == null || e.BytesRecorded <= 0) return;

        var fmt = cap.WaveFormat;
        int channels = fmt.Channels;
        uint sampleRate = (uint)fmt.SampleRate;
        bool isFloat = fmt.Encoding == WaveFormatEncoding.IeeeFloat
            || (fmt is WaveFormatExtensible ext && ext.SubFormat == SubtypeIeeeFloat);
        int bytesPerSample = fmt.BitsPerSample / 8;
        int frameBytes = channels * bytesPerSample;
        if (frameBytes <= 0) return;

        int frames = e.BytesRecorded / frameBytes;
        for (int f = 0; f < frames; f++)
        {
            float l = 0f, r = 0f;
            int off = f * frameBytes;
            if (isFloat && bytesPerSample == 4)
            {
                l = BitConverter.ToSingle(e.Buffer, off);
                r = channels > 1 ? BitConverter.ToSingle(e.Buffer, off + 4) : l;
            }
            else if (!isFloat && bytesPerSample == 4)
            {
                l = BitConverter.ToInt32(e.Buffer, off) / 2147483648f;
                r = channels > 1 ? BitConverter.ToInt32(e.Buffer, off + 4) / 2147483648f : l;
            }
            else if (bytesPerSample == 3)
            {
                int iL = (e.Buffer[off] << 8) | (e.Buffer[off + 1] << 16) | (e.Buffer[off + 2] << 24);
                l = iL / 2147483648f;
                if (channels > 1)
                {
                    int iR = (e.Buffer[off + 3] << 8) | (e.Buffer[off + 4] << 16) | (e.Buffer[off + 5] << 24);
                    r = iR / 2147483648f;
                }
                else r = l;
            }
            else if (bytesPerSample == 2)
            {
                l = BitConverter.ToInt16(e.Buffer, off) / 32768f;
                r = channels > 1 ? BitConverter.ToInt16(e.Buffer, off + 2) / 32768f : l;
            }

            short sL = (short)Math.Clamp(l * 32767f, -32768f, 32767f);
            short sR = (short)Math.Clamp(r * 32767f, -32768f, 32767f);
            BinaryPrimitives.WriteInt16LittleEndian(_pendingPcm.AsSpan(_pendingBytes, 2), sL);
            BinaryPrimitives.WriteInt16LittleEndian(_pendingPcm.AsSpan(_pendingBytes + 2, 2), sR);
            _pendingBytes += 4;

            if (_pendingBytes >= _pendingPcm.Length)
            {
                SendAudioPacket(ep, sampleRate, _pendingPcm, _pendingBytes);
                _pendingBytes = 0;
            }
        }
    }

    private void SendAudioPacket(IPEndPoint ep, uint sampleRate, byte[] pcm, int pcmLen)
    {
        _packetBuf[0] = (byte)'A';
        _packetBuf[1] = (byte)'W';
        _packetBuf[2] = (byte)'A';
        _packetBuf[3] = (byte)'V';
        _packetBuf[4] = 1; // version
        _packetBuf[5] = 1; // Int16 LE stereo
        _packetBuf[6] = 2; // stereo
        _packetBuf[7] = 0;
        BinaryPrimitives.WriteUInt32LittleEndian(_packetBuf.AsSpan(8, 4), sampleRate);
        BinaryPrimitives.WriteUInt32LittleEndian(_packetBuf.AsSpan(12, 4), _seq++);
        Buffer.BlockCopy(pcm, 0, _packetBuf, 16, pcmLen);

        try
        {
            _udp.Send(_packetBuf, 16 + pcmLen, ep);
        }
        catch { }
    }

    // Automatically re-attach WASAPI Loopback whenever the user switches Windows default output devices!
    public void OnDefaultDeviceChanged(DataFlow flow, Role role, string defaultDeviceId)
    {
        if (flow == DataFlow.Render && role == Role.Multimedia && _streamingEnabled)
        {
            Task.Delay(250).ContinueWith(_ => StartCapture());
        }
    }

    public void OnDeviceStateChanged(string deviceId, DeviceState newState) { }
    public void OnDeviceAdded(string pwstrDeviceId) { }
    public void OnDeviceRemoved(string deviceId) { }
    public void OnPropertyValueChanged(string pwstrDeviceId, PropertyKey key) { }

    private void ExitApp()
    {
        _cts.Cancel();
        StopCapture();
        _enumerator.UnregisterEndpointNotificationCallback(this);
        _enumerator.Dispose();
        _udp.Dispose();
        _tray.Visible = false;
        _tray.Dispose();
        ExitThread();
    }
}
