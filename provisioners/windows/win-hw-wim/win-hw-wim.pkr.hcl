# =============================================================================
# win-hw-wim.pkr.hcl  —  Standalone Hyper-V bake for a golden Windows HW install.wim
#
# Flow: clone a pristine VM (built from your BYO base VHDX) -> WinRM in ->
#       run the ronin BAKE role -> Sysprep /generalize /shutdown ->
#       (post-build) capture the generalized VHDX to install.wim.
#
# NOT related to worker-images/azure.pkr.hcl. No azure-arm source, no gallery.
# Modeled on the provisioner ORDER of azure.pkr.hcl (bootstrap -> puppet ->
# restart -> sysprep) but with a Hyper-V source and a WIM capture output.
# =============================================================================

packer {
  required_plugins {
    hyperv = {
      source  = "github.com/hashicorp/hyperv"
      version = "= 1.1.5"
    }
  }
}

source "hyperv-vmcx" "nuc" {
  # Clone from the pristine base VM (register-base-vm.ps1 wraps the prepared VHDX).
  clone_from_vm_name = var.source_vm_name

  generation       = 2
  cpus             = var.cpus
  memory           = var.memory_mb
  switch_name      = var.switch_name
  output_directory = var.output_directory
  # Build the working VM (clone + its RAM-sized memory-state file) on the big data
  # disk; the default (C: system temp) is too small for a 32 GB memory file.
  temp_path = var.temp_path

  # Gen2 UEFI. Secure Boot template must match how the base VHDX was prepared.
  enable_secure_boot   = true
  secure_boot_template = "MicrosoftWindows"

  # WinRM — the HTTP listener + static NAT IP are set up at first logon by
  # scripts/unattend/set-bake-network.ps1 (dropped in by prepare-base-vhdx.ps1).
  # Use NTLM (message-encrypted), NOT Basic-over-HTTP: the NAT link is classified
  # a 'Public' network, and WinRM refuses to enable AllowUnencrypted there (the
  # firewall-exception guard blocks it), so Basic/plaintext auth can't be turned
  # on. NTLM needs no AllowUnencrypted and works with the local build account.
  communicator   = "winrm"
  winrm_username = var.winrm_username
  winrm_password = var.winrm_password
  winrm_use_ntlm = true
  winrm_timeout  = "15m"

  # Sysprep in the last provisioner shuts the VM down; let Packer treat that as done.
  shutdown_timeout = "5m"
  skip_export      = true
  skip_compaction  = true
}

build {
  name    = "win-hw-wim-bake"
  sources = ["source.hyperv-vmcx.nuc"]

  provisioner "shell-local" {
    only               = var.smoke_readiness ? ["hyperv-vmcx.nuc"] : ["hyperv-vmcx.ungated"]
    tempfile_extension = ".cmd"
    inline             = ["powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File scripts\\winrm-smoke-host.ps1 -Phase initial"]
  }

  provisioner "file" {
    content     = "WinRM smoke before reboot"
    destination = "C:/Windows/Temp/winrm-smoke-before.txt"
    timeout     = "3m"
  }

  provisioner "powershell" {
    elevated_user     = var.winrm_username
    elevated_password = var.winrm_password
    inline = [
      "$ErrorActionPreference = 'Stop'",
      "$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())",
      "if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Provisioner was not elevated' }",
      "if ((Get-Content C:/Windows/Temp/winrm-smoke-before.txt -Raw) -ne 'WinRM smoke before reboot') { throw 'Small upload mismatch' }",
      "Write-Output ('WINRM-SMOKE before reboot elevated OK at ' + [DateTime]::UtcNow.ToString('o'))",
    ]
    timeout = "3m"
  }

  provisioner "file" {
    source      = "${var.temp_path}/winrm-smoke.bin"
    destination = "C:/Windows/Temp/winrm-smoke-before.bin"
    timeout     = "5m"
  }

  provisioner "powershell" {
    inline  = ["if ((Get-Item C:/Windows/Temp/winrm-smoke-before.bin -ErrorAction Stop).Length -ne 16MB) { throw 'Large upload size mismatch' }", "Write-Output ('WINRM-SMOKE before reboot large upload OK at ' + [DateTime]::UtcNow.ToString('o'))"]
    timeout = "3m"
  }

  provisioner "windows-restart" {
    restart_timeout = "10m"
  }

  provisioner "shell-local" {
    only               = var.smoke_readiness ? ["hyperv-vmcx.nuc"] : ["hyperv-vmcx.ungated"]
    tempfile_extension = ".cmd"
    inline             = ["powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File scripts\\winrm-smoke-host.ps1 -Phase post-restart"]
  }

  provisioner "file" {
    content     = "WinRM smoke after reboot"
    destination = "C:/Windows/Temp/winrm-smoke-after.txt"
    timeout     = "3m"
  }

  provisioner "powershell" {
    elevated_user     = var.winrm_username
    elevated_password = var.winrm_password
    inline = [
      "$ErrorActionPreference = 'Stop'",
      "$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())",
      "if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Provisioner was not elevated' }",
      "if ((Get-Content C:/Windows/Temp/winrm-smoke-after.txt -Raw) -ne 'WinRM smoke after reboot') { throw 'Small upload mismatch' }",
      "Write-Output ('WINRM-SMOKE after reboot elevated OK at ' + [DateTime]::UtcNow.ToString('o'))",
    ]
    timeout = "3m"
  }

  provisioner "file" {
    source      = "${var.temp_path}/winrm-smoke.bin"
    destination = "C:/Windows/Temp/winrm-smoke-after.bin"
    timeout     = "5m"
  }

  provisioner "powershell" {
    inline  = ["if ((Get-Item C:/Windows/Temp/winrm-smoke-after.bin -ErrorAction Stop).Length -ne 16MB) { throw 'Large upload size mismatch' }", "Write-Output ('WINRM-SMOKE after reboot large upload OK at ' + [DateTime]::UtcNow.ToString('o'))"]
    timeout = "3m"
  }

  provisioner "shell-local" {
    tempfile_extension = ".cmd"
    inline = [
      "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File scripts\\winrm-smoke-host.ps1 -Phase completion",
      "echo WIM-WATCHDOG-STOP: WinRM smoke complete",
    ]
  }
}
