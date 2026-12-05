using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Windows.Forms;

[assembly: AssemblyTitle("CareDisk")]
[assembly: AssemblyDescription("Safe disk cleaner for the system drive")]
[assembly: AssemblyCompany("CareDisk Project")]
[assembly: AssemblyProduct("CareDisk")]
[assembly: AssemblyCopyright("MIT License")]
[assembly: AssemblyVersion("1.0.0.0")]
[assembly: AssemblyFileVersion("1.0.0.0")]

static class Program
{
    const string ResourceName = "CareDisk.ps1";

    [STAThread]
    static int Main(string[] args)
    {
        try
        {
            string baseDir = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "CareDisk", "app");
            Directory.CreateDirectory(baseDir);

            string scriptPath = Path.Combine(baseDir, "CareDisk.ps1");
            ExtractScript(scriptPath);

            var psi = new ProcessStartInfo
            {
                FileName = "powershell.exe",
                Arguments = "-NoProfile -ExecutionPolicy Bypass -File \"" + scriptPath + "\"",
                UseShellExecute = false,
                CreateNoWindow = true,
                WorkingDirectory = baseDir
            };
            Process.Start(psi);
            return 0;
        }
        catch (Exception ex)
        {
            MessageBox.Show(
                "CareDisk could not start.\r\n\r\n" + ex.Message,
                "CareDisk",
                MessageBoxButtons.OK,
                MessageBoxIcon.Error);
            return 1;
        }
    }

    static void ExtractScript(string target)
    {
        Assembly asm = Assembly.GetExecutingAssembly();
        using (Stream src = asm.GetManifestResourceStream(ResourceName))
        {
            if (src == null)
                throw new InvalidOperationException("Embedded script not found: " + ResourceName);

            using (FileStream dst = new FileStream(target, FileMode.Create, FileAccess.Write, FileShare.Read))
            {
                byte[] buffer = new byte[81920];
                int read;
                while ((read = src.Read(buffer, 0, buffer.Length)) > 0)
                    dst.Write(buffer, 0, read);
            }
        }
    }
}
