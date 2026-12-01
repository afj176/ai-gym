[Setup]
AppId=AiGym.Desktop
AppName=AI Gym
AppMutex=Local\AiGym.Desktop.App
AppVersion={#AppVersion}
AppPublisher=AI Gym
DefaultDirName={localappdata}\Programs\AiGym
DefaultGroupName=AI Gym
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible and not arm64
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.22000
DisableProgramGroupPage=yes
DisableWelcomePage=no
WizardStyle=modern dynamic
WizardImageFile=art\welcome.png
WizardImageFileDynamicDark=art\welcome.png
WizardSmallImageFile=art\header.png
WizardSmallImageFileDynamicDark=art\header.png
SetupIconFile=installer.ico
OutputDir={#OutputPath}
OutputBaseFilename=AiGym-{#AppVersion}-Setup-x64
Compression=lzma2/fast
SolidCompression=yes
CloseApplications=yes
RestartApplications=no
UninstallDisplayIcon={app}\AiGym.exe
[Files]
; Scope's art for the wizard pages, drawn by make_art.py. Loaded by the code below, never installed.
Source: "art\*.png"; Flags: dontcopy
Source: "{#PayloadDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs; Excludes: "portable.flag,data\*,ui-qa-data\*"
[Icons]
Name: "{group}\AI Gym"; Filename: "{app}\AiGym.exe"; AppUserModelID: "AiGym.Desktop"
[Run]
Filename: "{app}\AiGym.exe"; Description: "Open AI Gym"; Flags: nowait postinstall skipifsilent

[Code]
{ Scope marks every wizard page: he welcomes, points at the folder, gets set, waits while apps close,
  catches and fits the files, saves a checkpoint, and celebrates. Poses follow the installer. moments
  in shared/brand/scope.json. The art is decoration: if a picture fails to load, Setup carries on. }
var
  InstallArt: TBitmapImage;
  InstallStage: Integer;

procedure ShowPose(Image: TBitmapImage; const FileName: String);
begin
  try
    Image.PngImage.LoadFromFile(ExpandConstant('{tmp}\') + FileName);
  except
  end;
end;

procedure InitializeWizard;
begin
  { Unpack the art once, up front: files cannot be extracted while the app's own files are being installed. }
  try
    ExtractTemporaryFiles('{tmp}\*.png');
  except
  end;
  ShowPose(WizardForm.WizardBitmapImage2, 'finished.png');
  InstallArt := TBitmapImage.Create(WizardForm);
  InstallArt.Parent := WizardForm.InstallingPage;
  InstallArt.Stretch := True;
  InstallArt.Width := ScaleX(240);
  InstallArt.Height := ScaleY(160);
  InstallArt.Left := (WizardForm.InstallingPage.ClientWidth - InstallArt.Width) div 2;
  InstallArt.Top := WizardForm.InstallingPage.ClientHeight - InstallArt.Height;
  InstallArt.Anchors := [akLeft, akRight, akBottom];
  InstallStage := 1;
  ShowPose(InstallArt, 'installing-1.png');
end;

procedure CurPageChanged(CurPageID: Integer);
begin
  case CurPageID of
    wpSelectDir: ShowPose(WizardForm.WizardSmallBitmapImage, 'page-choose-folder.png');
    wpReady: ShowPose(WizardForm.WizardSmallBitmapImage, 'page-ready.png');
    wpPreparing: ShowPose(WizardForm.WizardSmallBitmapImage, 'page-preparing.png');
    wpInstalling: ShowPose(WizardForm.WizardSmallBitmapImage, 'header.png');
  end;
end;

procedure CurInstallProgressChanged(CurProgress, MaxProgress: Integer);
var
  Stage: Integer;
begin
  if MaxProgress <= 0 then Exit;
  if CurProgress < MaxProgress div 3 then Stage := 1
  else if CurProgress < (MaxProgress div 3) * 2 then Stage := 2
  else Stage := 3;
  if Stage <> InstallStage then
  begin
    InstallStage := Stage;
    ShowPose(InstallArt, 'installing-' + IntToStr(Stage) + '.png');
  end;
end;

[InstallDelete]
; Files earlier releases installed that this one no longer ships: the WebView2 libraries, Windows AI /
; ONNX Runtime / DirectML files the full Windows App SDK package brought in, the retired profile import
; script and retrieval adapter table, and retired assets. Setup
; only adds and replaces files, so without these entries an upgrade would leave them in place. Only
; paths inside {app}; the user's profile lives elsewhere and is never touched.
Type: filesandordirs; Name: "{app}\NpuDetect"
Type: files; Name: "{app}\AiGym.pdb"
Type: files; Name: "{app}\Import-DbCowboyProfile.ps1"
Type: files; Name: "{app}\model-runtime\RetrievalAdapters.json"
Type: files; Name: "{app}\Assets\Brand\logo-dark.png"
Type: files; Name: "{app}\Assets\Brand\logo-light.png"
Type: files; Name: "{app}\Assets\Brand\symbol.png"
Type: files; Name: "{app}\Assets\Brand\mascot.png"
Type: files; Name: "{app}\Assets\Brand\wordmark-dark.png"
Type: files; Name: "{app}\Assets\Brand\wordmark-light.png"
Type: filesandordirs; Name: "{app}\Assets\Brand\mascot"
Type: files; Name: "{app}\DirectML.dll"
Type: files; Name: "{app}\Microsoft.Graphics.Imaging.dll"
Type: files; Name: "{app}\Microsoft.Graphics.Imaging.Projection.dll"
Type: files; Name: "{app}\Microsoft.Graphics.Imaging.winmd"
Type: files; Name: "{app}\Microsoft.Graphics.ImagingInternal.ImageObjectRemover.winmd"
Type: files; Name: "{app}\Microsoft.Graphics.ImagingInternal.winmd"
Type: files; Name: "{app}\Microsoft.Graphics.Internal.Imaging.winmd"
Type: files; Name: "{app}\Microsoft.ML.OnnxRuntime.dll"
Type: files; Name: "{app}\Microsoft.Web.WebView2.Core.dll"
Type: files; Name: "{app}\Microsoft.Web.WebView2.Core.Projection.dll"
Type: files; Name: "{app}\Microsoft.Windows.AI.AICapabilities.dll"
Type: files; Name: "{app}\Microsoft.Windows.AI.ContentModerationInternal.winmd"
Type: files; Name: "{app}\Microsoft.Windows.AI.ContentSafety.dll"
Type: files; Name: "{app}\Microsoft.Windows.AI.ContentSafety.Projection.dll"
Type: files; Name: "{app}\Microsoft.Windows.AI.ContentSafety.winmd"
Type: files; Name: "{app}\Microsoft.Windows.AI.Foundation.Projection.dll"
Type: files; Name: "{app}\Microsoft.Windows.AI.Foundation.winmd"
Type: files; Name: "{app}\Microsoft.Windows.AI.FoundationInternal.winmd"
Type: files; Name: "{app}\Microsoft.Windows.AI.GenerativeInternal.winmd"
Type: files; Name: "{app}\Microsoft.Windows.AI.Imaging.dll"
Type: files; Name: "{app}\Microsoft.Windows.AI.Imaging.Projection.dll"
Type: files; Name: "{app}\Microsoft.Windows.AI.Imaging.winmd"
Type: files; Name: "{app}\Microsoft.Windows.AI.MachineLearning.dll"
Type: files; Name: "{app}\Microsoft.Windows.AI.MachineLearning.Projection.dll"
Type: files; Name: "{app}\Microsoft.Windows.AI.MachineLearning.winmd"
Type: files; Name: "{app}\Microsoft.Windows.AI.Projection.dll"
Type: files; Name: "{app}\Microsoft.Windows.AI.Text.dll"
Type: files; Name: "{app}\Microsoft.Windows.AI.Text.Projection.dll"
Type: files; Name: "{app}\Microsoft.Windows.AI.Text.winmd"
Type: files; Name: "{app}\Microsoft.Windows.AI.winmd"
Type: files; Name: "{app}\Microsoft.Windows.Internal.Vision.winmd"
Type: files; Name: "{app}\Microsoft.Windows.Private.Workloads.SessionManager.winmd"
Type: files; Name: "{app}\Microsoft.Windows.PrivateCommon.winmd"
Type: files; Name: "{app}\Microsoft.Windows.SemanticSearch.winmd"
Type: files; Name: "{app}\Microsoft.Windows.Vision.winmd"
Type: files; Name: "{app}\Microsoft.Windows.VisionInternal.winmd"
Type: files; Name: "{app}\Microsoft.Windows.Widgets.dll"
Type: files; Name: "{app}\Microsoft.Windows.Widgets.Projection.dll"
Type: files; Name: "{app}\Microsoft.Windows.Widgets.winmd"
Type: files; Name: "{app}\Microsoft.Windows.Workloads.dll"
Type: files; Name: "{app}\Microsoft.Windows.Workloads.Resources.dll"
Type: files; Name: "{app}\Microsoft.Windows.Workloads.Resources_ec.dll"
Type: files; Name: "{app}\Microsoft.Windows.Workloads.winmd"
Type: files; Name: "{app}\Microsoft.WindowsAppRuntime.Insights.Resource.dll"
Type: files; Name: "{app}\onnxruntime.dll"
Type: files; Name: "{app}\onnxruntime_providers_shared.dll"
Type: files; Name: "{app}\SessionHandleIPCProxyStub.dll"
Type: files; Name: "{app}\System.Numerics.Tensors.dll"
Type: files; Name: "{app}\WebView2Loader.dll"
Type: files; Name: "{app}\WindowsAppRuntime.DeploymentExtensions.OneCore.dll"
Type: files; Name: "{app}\WindowsAppRuntime.png"
Type: files; Name: "{app}\WindowsAppSdk.AppxDeploymentExtensions.Desktop-EventLog-Instrumentation.dll"
Type: files; Name: "{app}\WindowsAppSdk.AppxDeploymentExtensions.Desktop.dll"
Type: files; Name: "{app}\workloads.365.json"
Type: files; Name: "{app}\workloads.j32.json"
Type: files; Name: "{app}\workloads.json"
Type: files; Name: "{app}\workloads.lnl.json"
Type: files; Name: "{app}\workloads.qnn.json"
Type: files; Name: "{app}\workloads.stx.json"
