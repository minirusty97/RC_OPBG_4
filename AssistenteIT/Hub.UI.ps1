#requires -version 5.1

if (-not ('AssistenteIT.HubSurface' -as [type])) {
    Add-Type -Path (Join-Path $PSScriptRoot 'Hub.Style.cs') -ReferencedAssemblies System.dll,System.Drawing.dll,System.Windows.Forms.dll -ErrorAction Stop
}

$hubColors=@{
    Canvas=[AssistenteIT.HubTheme]::Canvas
    Surface=[Drawing.Color]::White
    Card=[AssistenteIT.HubTheme]::Surface
    Border=[AssistenteIT.HubTheme]::Outline
    Ink=[AssistenteIT.HubTheme]::Ink
    Muted=[AssistenteIT.HubTheme]::Muted
    Accent=[AssistenteIT.HubTheme]::Accent
    Ready=[Drawing.ColorTranslator]::FromHtml('#16704F')
    Pending=[Drawing.ColorTranslator]::FromHtml('#905A0D')
    Error=[Drawing.ColorTranslator]::FromHtml('#AD3548')
}
$script:StatusRows=@{}
$hubBold=New-Object Drawing.Font('Segoe UI Semibold',10)
$hubStatusFont=New-Object Drawing.Font('Segoe UI',10)
$hubTitleFont=New-Object Drawing.Font('Segoe UI Semibold',16)
$hubCardTitleFont=New-Object Drawing.Font('Segoe UI Semibold',14)
$hubToolTip=New-Object Windows.Forms.ToolTip
$hubToolTip.ShowAlways=$true
$hubToolTip.AutoPopDelay=12000

function New-AssistenteITHubLabel {
    param([string]$Text,[Drawing.Color]$Color=$hubColors.Ink)
    $label=New-Object Windows.Forms.Label
    $label.Text=$Text
    $label.ForeColor=$Color
    $label.BackColor=[Drawing.Color]::Transparent
    $label.Dock='Fill'
    $label.TextAlign='MiddleLeft'
    $label.AutoEllipsis=$true
    $label.Margin=New-Object Windows.Forms.Padding(0)
    return $label
}

function New-AssistenteITHubButton {
    param([string]$Text,[int]$Width,[switch]$Primary)
    $button=New-Object AssistenteIT.HubAction
    $button.Text=$Text
    $button.Primary=[bool]$Primary
    $button.Size=New-Object Drawing.Size($Width,36)
    $button.Margin=New-Object Windows.Forms.Padding(0,3,7,3)
    return $button
}

function New-AssistenteITStatusSection {
    param([string]$Name,[string]$Title,[System.Collections.IDictionary]$Items,[Windows.Forms.Control[]]$Actions)
    $section=New-Object AssistenteIT.HubSurface
    $section.Name=$Name
    $section.AccessibleName=$Title
    $section.Font=$hubStatusFont
    $section.Dock='Fill'
    $section.DividerAbove=$true
    $section.Margin=New-Object Windows.Forms.Padding(0)
    $section.Padding=New-Object Windows.Forms.Padding(17,4,17,4)
    $section.ColumnCount=2
    $section.RowCount=1
    [void]$section.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle('Percent',100)))
    [void]$section.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle('AutoSize')))
    [void]$section.RowStyles.Add((New-Object Windows.Forms.RowStyle('Percent',100)))
    $section.SuspendLayout()

    $content=New-Object Windows.Forms.FlowLayoutPanel
    $content.Dock='Fill'
    $content.Margin=New-Object Windows.Forms.Padding(0)
    $content.BackColor=[Drawing.Color]::Transparent
    $content.Add_Layout({
        param($sender)
        if ($sender.Width -lt 320 -or $null -eq $sender.Parent -or $null -eq $sender.Parent.Parent) { return }
        $band=$sender.Parent
        $outer=$band.Parent
        $row=$outer.RowStyles[$outer.GetRow($band)]
        $needed=$sender.GetPreferredSize([Drawing.Size]::new($sender.Width,0)).Height
        $height=[Math]::Max(43,$needed+$band.Padding.Vertical)
        if ($row.Height -ne $height) { $row.Height=$height }
    })
    $heading=New-AssistenteITHubLabel $Title
    $heading.Font=$hubBold
    $heading.Dock='None'
    $heading.Size=New-Object Drawing.Size(118,33)
    $content.Controls.Add($heading)
    foreach ($id in $Items.Keys) {
        $item=New-Object Windows.Forms.FlowLayoutPanel
        $item.AutoSize=$true;$item.AutoSizeMode='GrowAndShrink';$item.WrapContents=$false
        $item.BackColor=[Drawing.Color]::Transparent
        $item.Margin=New-Object Windows.Forms.Padding(0,0,9,0)
        $dot=New-AssistenteITHubLabel '●' $hubColors.Pending
        $dot.Name='StatusDot-'+$id
        $label=New-AssistenteITHubLabel $Items[$id] $hubColors.Muted
        $value=New-AssistenteITHubLabel 'In attesa' $hubColors.Pending
        $value.Name='StatusValue-'+$id
        foreach ($caption in @($dot,$label,$value)) {
            $caption.Dock='None';$caption.AutoSize=$true
            $caption.Font=$hubStatusFont
            $caption.Margin=New-Object Windows.Forms.Padding(0,7,4,6)
        }
        $item.Controls.AddRange(@($dot,$label,$value))
        $content.Controls.Add($item)
        $script:StatusRows[$id]=[pscustomobject]@{Dot=$dot;Label=$label;Value=$value;State='Pending'}
    }
    $buttons=New-Object Windows.Forms.FlowLayoutPanel
    $buttons.AutoSize=$true
    $buttons.AutoSizeMode='GrowAndShrink'
    $buttons.WrapContents=$false
    $buttons.Margin=New-Object Windows.Forms.Padding(4,0,0,0)
    $buttons.Anchor='Right'
    $buttons.BackColor=[Drawing.Color]::Transparent
    foreach ($action in $Actions) {
        $action.Height=33
        $action.Margin=New-Object Windows.Forms.Padding(4,0,0,0)
        $buttons.Controls.Add($action)
    }
    $section.Controls.Add($content,0,0)
    $section.Controls.Add($buttons,1,0)
    $section.ResumeLayout($true)
    return $section
}

function Set-AssistenteITHubStatus {
    param([string]$Id,[ValidateSet('Ready','Pending','Error')][string]$State,[string]$Text,[string]$Detail)
    $row=$script:StatusRows[$Id]
    $row.State=$State
    $row.Dot.ForeColor=$hubColors[$State]
    $row.Value.ForeColor=$hubColors[$State]
    $row.Value.Text=$Text
    if (-not $Detail) { $Detail=$Text }
    $hubToolTip.SetToolTip($row.Dot,$Detail)
    $hubToolTip.SetToolTip($row.Label,$Detail)
    $hubToolTip.SetToolTip($row.Value,$Detail)
}

function New-AssistenteITHubTabs {
    param([switch]$Secondary)
    $tabs=New-Object AssistenteIT.HubTabControl
    $tabs.Dock='Fill'
    $tabs.Margin=New-Object Windows.Forms.Padding(0)
    $tabs.Secondary=[bool]$Secondary
    if ($Secondary) { $tabs.ItemSize=New-Object Drawing.Size(0,40) }
    return $tabs
}

function New-AssistenteITHubPage {
    param([string]$Text,[int]$Glyph)
    $page=New-Object AssistenteIT.HubTabPage
    $page.Text=$Text
    $page.Glyph=[char]$Glyph
    $page.BackColor=$hubColors.Surface
    return $page
}
