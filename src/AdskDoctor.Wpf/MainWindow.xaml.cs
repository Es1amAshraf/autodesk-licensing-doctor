using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace AdskDoctor.Wpf;

public partial class MainWindow : Window
{
    private readonly string _appDir;
    private readonly string _psExe;
    private readonly string _version;
    private string _lang = "en";
    private bool _busy;

    private sealed class LicProductItem
    {
        public string ProductKey { get; init; } = "";
        public string ProductVersion { get; init; } = "";
        public string Method { get; init; } = "";
        public string Display { get; init; } = "";
    }

    public MainWindow()
    {
        InitializeComponent();
        CmbLicMode.SelectedIndex = 0;
        _appDir = ResolveAppDir();
        _psExe = ResolvePowerShellExe();
        _version = Assembly.GetExecutingAssembly().GetName().Version?.ToString(3) ?? "1.5.9";

        LoadLogo();
        ApplyLanguage();
        _ = LoadLicenseProductsAsync();
    }

    private static string ResolveAppDir()
    {
        var baseDir = AppDomain.CurrentDomain.BaseDirectory.TrimEnd('\\', '/');
        var cur = new DirectoryInfo(baseDir);
        for (int i = 0; i < 6 && cur != null; i++, cur = cur.Parent)
        {
            if (File.Exists(Path.Combine(cur.FullName, "AdskDoctor.ps1")))
                return cur.FullName;
        }
        return baseDir;
    }

    private static string ResolvePowerShellExe()
    {
        var sysPs = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows),
            "System32", "WindowsPowerShell", "v1.0", "powershell.exe");
        return File.Exists(sysPs) ? sysPs : "powershell.exe";
    }

    private void LoadLogo()
    {
        try
        {
            var logoPath = Path.Combine(_appDir, "adskdoctor-logo.png");
            if (File.Exists(logoPath))
            {
                var bmp = new BitmapImage();
                bmp.BeginInit();
                bmp.UriSource = new Uri(logoPath, UriKind.Absolute);
                bmp.CacheOption = BitmapCacheOption.OnLoad;
                bmp.EndInit();
                LogoImg.Source = bmp;
            }
        }
        catch { }
    }

    private string T(string key) => Strings.Get(_lang, key);

    private void ApplyLanguage()
    {
        FlowDirection = _lang == "ar" ? FlowDirection.RightToLeft : FlowDirection.LeftToRight;
        Title = T("title");
        TxtHeaderTitle.Text = T("headerTitle");
        TxtSubtitle.Text = $"{T("subtitle")}  ·  v{_version}";
        BtnLang.Content = T("langBtn");
        BtnUpdate.Content = T("updateBtn");
        if (!_busy) TxtStatus.Text = T("ready");

        TxtQuickActions.Text = T("quickActions");
        TxtScanTitle.Text = T("scanTitle");
        TxtScanSub.Text = T("scanSub");
        TxtBackupTitle.Text = T("backupTitle");
        TxtBackupSub.Text = T("backupSub");
        TxtCleanTitle.Text = T("cleanTitle");
        TxtCleanSub.Text = T("cleanSub");
        TxtRepairTitle.Text = T("repairTitle");
        TxtRepairSub.Text = T("repairSub");
        TxtUndoTitle.Text = T("undoTitle");
        TxtUndoSub.Text = T("undoSub");

        TxtLicSection.Text = T("licSection");
        BtnLicRefresh.Content = T("licRefresh");
        BtnLicApply.Content = T("licApply");
        CmbModeUser.Content = T("licModeUser");
        CmbModeNet.Content = T("licModeNet");
        CmbModeStandalone.Content = T("licModeStandalone");
        CmbModeReset.Content = T("licModeReset");
        if (CmbLicProduct.ItemsSource is List<LicProductItem> curList && curList.Count == 1 && string.IsNullOrEmpty(curList[0].ProductKey))
        {
            CmbLicProduct.ItemsSource = new List<LicProductItem> { new() { Display = T("licNoProducts") } };
            CmbLicProduct.SelectedIndex = 0;
        }
        TxtDangerZone.Text = T("dangerZone");
        TxtPurgeTitle.Text = T("purgeTitle");
        TxtPurgeSub.Text = T("purgeSub");

        TxtLogHeader.Text = T("logHeader");
        BtnReport.Content = T("btnReport");
        BtnBundle.Content = T("btnBundle");
        BtnCopy.Content = T("btnCopy");
        BtnClear.Content = T("btnClear");
    }

    private void SetBusy(bool busy, string? status = null)
    {
        _busy = busy;
        ProgBar.IsIndeterminate = busy;
        StatusDot.Fill = (Brush)FindResource(busy ? "AccentRed" : "AccentGreen");
        TxtStatus.Text = status ?? T("ready");

        BtnScan.IsEnabled = !busy;
        BtnBackup.IsEnabled = !busy;
        BtnClean.IsEnabled = !busy;
        BtnRepair.IsEnabled = !busy;
        BtnUndo.IsEnabled = !busy;
        BtnPurge.IsEnabled = !busy;
        BtnUpdate.IsEnabled = !busy;
        BtnLicApply.IsEnabled = !busy;
        BtnLicRefresh.IsEnabled = !busy;
    }

    private void AppendLog(string line)
    {
        Dispatcher.Invoke(() =>
        {
            TxtLog.AppendText(line + Environment.NewLine);
            TxtLog.ScrollToEnd();
        });
    }

    private string ScriptPath(string name) => Path.Combine(_appDir, name);

    private bool EnsureScript(string name)
    {
        if (File.Exists(ScriptPath(name))) return true;
        MessageBox.Show(T("scriptMissing") + name, "UNLOCK DIGITAL", MessageBoxButton.OK, MessageBoxImage.Warning);
        return false;
    }

    private static string QuoteArg(string a) =>
        a.Contains(' ') || a.Contains('"') ? "\"" + a.Replace("\"", "\\\"") + "\"" : a;

    private async Task<int> RunScriptAsync(string title, string scriptName, params string[] extraArgs)
    {
        if (_busy)
        {
            MessageBox.Show(T("busyMsg"), "UNLOCK DIGITAL", MessageBoxButton.OK, MessageBoxImage.Information);
            return -1;
        }
        if (!EnsureScript(scriptName)) return -1;

        SetBusy(true, T("running") + title);
        AppendLog($"=== {title} ===");

        var argList = new List<string>
        {
            "-NoProfile", "-ExecutionPolicy", "Bypass",
            "-File", ScriptPath(scriptName)
        };
        argList.AddRange(extraArgs);

        int exitCode = -1;
        try
        {
            exitCode = await Task.Run(() =>
            {
                var psi = new ProcessStartInfo
                {
                    FileName = _psExe,
                    Arguments = string.Join(" ", argList.Select(QuoteArg)),
                    WorkingDirectory = _appDir,
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    RedirectStandardOutput = true,
                    RedirectStandardError = true,
                    StandardOutputEncoding = Encoding.UTF8,
                    StandardErrorEncoding = Encoding.UTF8
                };

                using var proc = new Process { StartInfo = psi, EnableRaisingEvents = true };
                proc.OutputDataReceived += (_, e) => { if (e.Data != null) AppendLog(e.Data); };
                proc.ErrorDataReceived += (_, e) => { if (e.Data != null) AppendLog("[ERR] " + e.Data); };
                proc.Start();
                proc.BeginOutputReadLine();
                proc.BeginErrorReadLine();
                proc.WaitForExit();
                return proc.ExitCode;
            });
        }
        catch (Exception ex)
        {
            AppendLog("[ERR] " + ex.Message);
        }
        finally
        {
            SetBusy(false, exitCode == 0 ? T("doneOk") : string.Format(T("doneErr"), exitCode));
        }
        return exitCode;
    }

    private async Task<(int ExitCode, string Output)> RunCaptureAsync(string scriptName, params string[] extraArgs)
    {
        var argList = new List<string>
        {
            "-NoProfile", "-ExecutionPolicy", "Bypass",
            "-File", ScriptPath(scriptName)
        };
        argList.AddRange(extraArgs);

        return await Task.Run(() =>
        {
            var psi = new ProcessStartInfo
            {
                FileName = _psExe,
                Arguments = string.Join(" ", argList.Select(QuoteArg)),
                WorkingDirectory = _appDir,
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                StandardOutputEncoding = Encoding.UTF8,
                StandardErrorEncoding = Encoding.UTF8
            };
            psi.Environment["ADSKDOCTOR_NOLOG"] = "1";

            using var proc = Process.Start(psi);
            if (proc == null) return (-1, "");
            var stdout = proc.StandardOutput.ReadToEnd();
            var stderr = proc.StandardError.ReadToEnd();
            proc.WaitForExit();
            return (proc.ExitCode, stdout + "\n" + stderr);
        });
    }

    private void BtnLang_Click(object sender, RoutedEventArgs e)
    {
        _lang = _lang == "en" ? "ar" : "en";
        ApplyLanguage();
    }

    private async void BtnScan_Click(object sender, RoutedEventArgs e)
    {
        var rep = Path.Combine(_appDir, "report.html");
        await RunScriptAsync(T("scanTitle"), "AdskDoctor.ps1", "-Html", "-Export", rep);
        if (File.Exists(rep))
        {
            try { Process.Start(new ProcessStartInfo(rep) { UseShellExecute = true }); } catch { }
        }
    }

    private async void BtnBackup_Click(object sender, RoutedEventArgs e) =>
        await RunScriptAsync(T("backupTitle"), "Backup.ps1");

    private async void BtnClean_Click(object sender, RoutedEventArgs e)
    {
        var r = MessageBox.Show(T("cleanAsk"), T("cleanTitle"), MessageBoxButton.YesNoCancel, MessageBoxImage.Question);
        if (r == MessageBoxResult.Cancel) return;
        if (r == MessageBoxResult.Yes) await RunScriptAsync(T("cleanTitle"), "Clean.ps1", "-Apply");
        else await RunScriptAsync(T("cleanTitle"), "Clean.ps1");
    }

    private async void BtnRepair_Click(object sender, RoutedEventArgs e)
    {
        if (!EnsureScript("Repair.ps1")) return;
        var r = MessageBox.Show(T("repairAsk"), T("repairTitle"), MessageBoxButton.YesNoCancel, MessageBoxImage.Question);
        if (r == MessageBoxResult.Cancel) return;

        var args = new List<string>();
        if (r == MessageBoxResult.Yes)
        {
            args.Add("-Apply");
            var (_, checkOut) = await RunCaptureAsync("Repair.ps1", "-CheckOnly");
            var m = Regex.Match(checkOut, @"CHECKRESULT missing=([^\r\n]*)");
            var o = Regex.Match(checkOut, @"CHECKRESULT_OUTDATED outdated=([^\r\n]*)");
            var auto = new HashSet<string>(new[] { "ADLS", "AdSSO", "Identity", "WebView2", "ODIS" });

            if (!m.Success)
            {
                var q = MessageBox.Show(T("repairAskDir"), T("repairTitle"), MessageBoxButton.YesNo, MessageBoxImage.Question);
                if (q == MessageBoxResult.Yes)
                {
                    var dlg = new Microsoft.Win32.OpenFolderDialog();
                    if (dlg.ShowDialog() == true && !string.IsNullOrWhiteSpace(dlg.FolderName))
                    {
                        args.Add("-InstallerDir");
                        args.Add(dlg.FolderName);
                    }
                }
            }
            else
            {
                var missing = m.Groups[1].Value.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
                var outdated = o.Success
                    ? o.Groups[1].Value.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
                    : Array.Empty<string>();
                if (missing.Concat(outdated).Any(tok => auto.Contains(tok)))
                    args.Add("-AllowDownload");
            }
        }

        await RunScriptAsync(T("repairTitle"), "Repair.ps1", args.ToArray());
    }

    private async void BtnUndo_Click(object sender, RoutedEventArgs e)
    {
        var backupsRoot = Path.Combine(_appDir, "backups");
        if (!Directory.Exists(backupsRoot))
        {
            MessageBox.Show(T("noBackups"), "UNLOCK DIGITAL", MessageBoxButton.OK, MessageBoxImage.Information);
            return;
        }
        var dirs = new DirectoryInfo(backupsRoot).GetDirectories()
            .Where(d => File.Exists(Path.Combine(d.FullName, "UNDO.ps1")))
            .OrderByDescending(d => d.LastWriteTimeUtc)
            .ToList();
        if (dirs.Count == 0)
        {
            MessageBox.Show(T("noBackups"), "UNLOCK DIGITAL", MessageBoxButton.OK, MessageBoxImage.Information);
            return;
        }

        var latest = dirs[0];
        var undoPath = Path.Combine(latest.FullName, "UNDO.ps1");
        var mfPath = Path.Combine(latest.FullName, "manifest.json");
        if (File.Exists(mfPath))
        {
            try
            {
                using var doc = JsonDocument.Parse(File.ReadAllText(mfPath));
                if (doc.RootElement.TryGetProperty("UndoSha256", out var shaProp))
                {
                    var expected = shaProp.GetString();
                    using var sha = SHA256.Create();
                    using var fs = File.OpenRead(undoPath);
                    var actual = BitConverter.ToString(sha.ComputeHash(fs)).Replace("-", "");
                    if (!string.IsNullOrEmpty(expected) && !string.Equals(expected, actual, StringComparison.OrdinalIgnoreCase))
                    {
                        MessageBox.Show(T("undoTampered"), T("undoTitle"), MessageBoxButton.OK, MessageBoxImage.Error);
                        return;
                    }
                }
            }
            catch { }
        }

        var confirm = MessageBox.Show(T("undoConfirm") + latest.Name + " ?", T("undoTitle"), MessageBoxButton.YesNo, MessageBoxImage.Warning);
        if (confirm != MessageBoxResult.Yes) return;

        await RunScriptAsync(T("undoTitle") + ": " + latest.Name, Path.Combine("backups", latest.Name, "UNDO.ps1"));
    }

    private async void BtnPurge_Click(object sender, RoutedEventArgs e)
    {
        var r = MessageBox.Show(T("purgeAsk"), T("purgeTitle"), MessageBoxButton.YesNo, MessageBoxImage.Warning);
        if (r != MessageBoxResult.Yes) return;
        await RunScriptAsync(T("purgeTitle"), "Purge.ps1", "-Apply");
    }

    private async Task LoadLicenseProductsAsync()
    {
        if (!File.Exists(ScriptPath("LicenseMode.ps1"))) return;
        try
        {
            var (_, output) = await RunCaptureAsync("LicenseMode.ps1", "-ListJson");
            var idx = output.IndexOf('{');
            if (idx < 0) return;
            using var doc = JsonDocument.Parse(output[idx..].Trim());
            if (!doc.RootElement.TryGetProperty("products", out var prods)) return;

            var list = new List<LicProductItem>();
            foreach (var p in prods.EnumerateArray())
            {
                var key = p.GetProperty("productKey").GetString() ?? "";
                var ver = p.GetProperty("productVersion").GetString() ?? "";
                var method = p.TryGetProperty("method", out var mProp) ? (mProp.GetString() ?? "?") : "?";
                var label = p.TryGetProperty("label", out var lProp) ? (lProp.GetString() ?? key) : key;
                list.Add(new LicProductItem
                {
                    ProductKey = key,
                    ProductVersion = ver,
                    Method = method,
                    Display = $"{label} ({ver}) [{method}]"
                });
            }
            if (list.Count == 0)
            {
                list.Add(new LicProductItem { Display = T("licNoProducts") });
                BtnLicApply.IsEnabled = false;
            }
            else if (!_busy)
            {
                BtnLicApply.IsEnabled = true;
            }
            CmbLicProduct.ItemsSource = list;
            CmbLicProduct.SelectedIndex = 0;
            if (CmbLicMode.SelectedIndex < 0) CmbLicMode.SelectedIndex = 0;
        }
        catch
        {
            CmbLicProduct.ItemsSource = new List<LicProductItem> { new() { Display = T("licNoProducts") } };
            CmbLicProduct.SelectedIndex = 0;
            BtnLicApply.IsEnabled = false;
        }
    }

    private async void BtnLicRefresh_Click(object sender, RoutedEventArgs e) =>
        await LoadLicenseProductsAsync();

    private void CmbLicMode_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (TxtLicServers == null) return;
        if (CmbLicMode.SelectedItem is ComboBoxItem item && Equals(item.Tag, "NETWORK"))
            TxtLicServers.Visibility = Visibility.Visible;
        else
            TxtLicServers.Visibility = Visibility.Collapsed;
    }

    private async void BtnLicApply_Click(object sender, RoutedEventArgs e)
    {
        if (CmbLicProduct.SelectedItem is not LicProductItem prod || string.IsNullOrEmpty(prod.ProductKey)) return;
        if (CmbLicMode.SelectedItem is not ComboBoxItem modeItem || modeItem.Tag is not string mode) return;

        var args = new List<string>
        {
            "-ProductKey", prod.ProductKey,
            "-ProductVersion", prod.ProductVersion,
            "-LicenseType", mode,
            "-Apply"
        };
        if (mode == "NETWORK" && !string.IsNullOrWhiteSpace(TxtLicServers.Text))
        {
            args.Add("-LicServers");
            args.Add(TxtLicServers.Text.Trim());
        }
        await RunScriptAsync(T("licSection"), "LicenseMode.ps1", args.ToArray());
        await LoadLicenseProductsAsync();
    }

    private async void BtnUpdate_Click(object sender, RoutedEventArgs e)
    {
        if (_busy)
        {
            MessageBox.Show(T("busyMsg"), "UNLOCK DIGITAL", MessageBoxButton.OK, MessageBoxImage.Information);
            return;
        }
        if (!EnsureScript("Update.ps1")) return;

        SetBusy(true, T("updateBtn"));
        try
        {
            var (_, checkOut) = await RunCaptureAsync("Update.ps1", "-Check", "-CurrentVersion", _version);
            var kv = ParseUpdateResult(checkOut);
            if (kv.TryGetValue("error", out var err))
            {
                MessageBox.Show(T("updateFailed") + err, T("updateBtn"), MessageBoxButton.OK, MessageBoxImage.Warning);
                return;
            }
            if (!kv.TryGetValue("available", out var avail) || avail != "1")
            {
                var latest = kv.TryGetValue("latest", out var l) ? l : _version;
                MessageBox.Show(string.Format(T("updateUpToDate"), latest), T("updateBtn"), MessageBoxButton.OK, MessageBoxImage.Information);
                return;
            }
            var newVer = kv["latest"];
            var q = MessageBox.Show(string.Format(T("updateAvailable"), newVer, _version), T("updateBtn"), MessageBoxButton.YesNo, MessageBoxImage.Question);
            if (q != MessageBoxResult.Yes) return;

            var (_, dlOut) = await RunCaptureAsync("Update.ps1", "-Download", "-CurrentVersion", _version);
            var dl = ParseUpdateResult(dlOut);
            if (!dl.TryGetValue("staged", out var staged) || !dl.TryGetValue("apply", out var apply) || dl.ContainsKey("error"))
            {
                MessageBox.Show(T("updateFailed") + (dl.TryGetValue("error", out var e2) ? e2 : "unknown"), T("updateBtn"), MessageBoxButton.OK, MessageBoxImage.Error);
                return;
            }

            MessageBox.Show(string.Format(T("updateReady"), dl["version"]), T("updateBtn"), MessageBoxButton.OK, MessageBoxImage.Information);
            var applyArgs = new[]
            {
                "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", apply,
                "-WaitPid", Environment.ProcessId.ToString(),
                "-StagingDir", staged,
                "-TargetDir", _appDir,
                "-ExeName", "UNLOCK-DIGITAL-AdskDoctor.exe"
            };
            Process.Start(new ProcessStartInfo
            {
                FileName = _psExe,
                Arguments = string.Join(" ", applyArgs.Select(QuoteArg)),
                UseShellExecute = false,
                CreateNoWindow = true
            });
            Close();
        }
        finally
        {
            if (IsLoaded) SetBusy(false);
        }
    }

    private static Dictionary<string, string> ParseUpdateResult(string output)
    {
        var dict = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        var line = output.Split('\n').LastOrDefault(l => l.Contains("UPDATERESULT ", StringComparison.Ordinal));
        if (string.IsNullOrWhiteSpace(line)) return dict;
        var rest = line[(line.IndexOf("UPDATERESULT ", StringComparison.Ordinal) + 13)..].Trim();
        if (rest.StartsWith("error=", StringComparison.OrdinalIgnoreCase))
        {
            dict["error"] = rest[6..].Trim();
            return dict;
        }
        var keys = new[] { "staged", "version", "apply", "source", "current", "latest", "available", "error" };
        foreach (var k in keys)
        {
            var m = Regex.Match(rest, $@"\b{k}=(.*?)(?=\s+(?:staged|version|apply|source|current|latest|available|error)=|$)");
            if (m.Success) dict[k] = m.Groups[1].Value.Trim();
        }
        return dict;
    }

    private void BtnReport_Click(object sender, RoutedEventArgs e)
    {
        var rep = Path.Combine(_appDir, "report.html");
        if (File.Exists(rep))
            Process.Start(new ProcessStartInfo(rep) { UseShellExecute = true });
        else
            MessageBox.Show(T("noReport"), "UNLOCK DIGITAL", MessageBoxButton.OK, MessageBoxImage.Information);
    }

    private void BtnBundle_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var outZip = Path.Combine(_appDir, $"AdskDoctor-Support-{DateTime.Now:yyyyMMdd-HHmmss}.zip");
            using (var zip = ZipFile.Open(outZip, ZipArchiveMode.Create))
            {
                var rep = Path.Combine(_appDir, "report.html");
                if (File.Exists(rep)) zip.CreateEntryFromFile(rep, "report.html");
                var logDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "UNLOCK DIGITAL", "logs");
                if (Directory.Exists(logDir))
                {
                    foreach (var f in new DirectoryInfo(logDir).GetFiles("*.log").OrderByDescending(x => x.LastWriteTimeUtc).Take(10))
                        zip.CreateEntryFromFile(f.FullName, Path.Combine("logs", f.Name));
                }
            }
            MessageBox.Show(string.Format(T("bundleDone"), outZip), "UNLOCK DIGITAL", MessageBoxButton.OK, MessageBoxImage.Information);
        }
        catch (Exception ex)
        {
            MessageBox.Show(ex.Message, "UNLOCK DIGITAL", MessageBoxButton.OK, MessageBoxImage.Error);
        }
    }

    private void BtnCopy_Click(object sender, RoutedEventArgs e)
    {
        if (!string.IsNullOrEmpty(TxtLog.Text))
        {
            Clipboard.SetText(TxtLog.Text);
            AppendLog(">> " + T("copied"));
        }
    }

    private void BtnClear_Click(object sender, RoutedEventArgs e) => TxtLog.Clear();
}
