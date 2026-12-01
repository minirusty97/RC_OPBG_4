using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace AssistenteIT
{
    [Flags]
    public enum HubCorners
    {
        Top = 1,
        Bottom = 2,
        All = Top | Bottom
    }

    public static class HubTheme
    {
        public static readonly Color Canvas = ColorTranslator.FromHtml("#EDF2F8");
        public static readonly Color Surface = ColorTranslator.FromHtml("#F4F7FB");
        public static readonly Color Outline = ColorTranslator.FromHtml("#D7E1EE");
        public static readonly Color Ink = ColorTranslator.FromHtml("#182B45");
        public static readonly Color Muted = ColorTranslator.FromHtml("#526581");
        public static readonly Color Accent = ColorTranslator.FromHtml("#1959A8");
        public static readonly Color Tint = ColorTranslator.FromHtml("#E5EFFC");
        public static readonly Color Hover = ColorTranslator.FromHtml("#EBF2FC");
        public static readonly Color Focus = ColorTranslator.FromHtml("#448DDD");
        public static readonly Color Disabled = ColorTranslator.FromHtml("#E8EDF4");
        public static readonly Color DisabledInk = ColorTranslator.FromHtml("#657590");

        private static GraphicsPath Round(RectangleF bounds, int radius, HubCorners corners)
        {
            var path = new GraphicsPath();
            float r = Math.Min(radius, Math.Min(bounds.Width, bounds.Height) / 2);
            float top = (corners & HubCorners.Top) != 0 ? r : 0;
            float bottom = (corners & HubCorners.Bottom) != 0 ? r : 0;
            float x = bounds.Left, y = bounds.Top, right = bounds.Right, end = bounds.Bottom;
            path.AddLine(x + top, y, right - top, y);
            if (top > 0)
                path.AddArc(right - 2 * top, y, 2 * top, 2 * top, 270, 90);
            path.AddLine(right, y + top, right, end - bottom);
            if (bottom > 0)
            {
                path.AddArc(right - 2 * bottom, end - 2 * bottom, 2 * bottom, 2 * bottom, 0, 90);
                path.AddLine(right - bottom, end, x + bottom, end);
                path.AddArc(x, end - 2 * bottom, 2 * bottom, 2 * bottom, 90, 90);
            }
            else
                path.AddLine(right, end, x, end);
            path.AddLine(x, end - bottom, x, y + top);
            if (top > 0)
                path.AddArc(x, y, 2 * top, 2 * top, 180, 90);
            path.CloseFigure();
            return path;
        }

        internal static void Box(Graphics graphics, Rectangle bounds, int radius, Color fill, Color outline, HubCorners corners = HubCorners.All)
        {
            if (bounds.Width < 2 || bounds.Height < 2)
                return;
            var state = graphics.Save();
            try
            {
                graphics.SmoothingMode = SmoothingMode.AntiAlias;
                RectangleF shapeBounds = bounds;
                if (!outline.IsEmpty)
                    shapeBounds.Inflate(-0.5f, -0.5f);
                using (var shape = Round(shapeBounds, radius, corners))
                using (var brush = new SolidBrush(fill))
                {
                    graphics.FillPath(brush, shape);
                    if (!outline.IsEmpty)
                        using (var pen = new Pen(outline))
                            graphics.DrawPath(pen, shape);
                }
            }
            finally { graphics.Restore(state); }
        }
    }

    public sealed class HubWindow : Form
    {
        private const int BorderColor = 34;
        private const int CaptionColor = 35;
        private const int CaptionTextColor = 36;

        [DllImport("dwmapi.dll")]
        private static extern int DwmSetWindowAttribute(IntPtr window, int attribute, ref int value, int size);

        public bool CaptionPaletteApplied { get; private set; }

        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            CaptionPaletteApplied = !SystemInformation.HighContrast && SetWindowColor(CaptionColor, HubTheme.Canvas);
            if (CaptionPaletteApplied)
            {
                SetWindowColor(CaptionTextColor, HubTheme.Ink);
                SetWindowColor(BorderColor, HubTheme.Outline);
            }
        }

        private bool SetWindowColor(int attribute, Color color)
        {
            int value = ColorTranslator.ToWin32(color);
            return DwmSetWindowAttribute(Handle, attribute, ref value, sizeof(int)) >= 0;
        }
    }

    public sealed class HubSurface : TableLayoutPanel
    {
        public Color Fill { get; set; }
        public Color Outline { get; set; }
        public int Radius { get; set; }
        public HubCorners Corners { get; set; }
        public bool DividerAbove { get; set; }
        public bool DividerBelow { get; set; }

        public HubSurface()
        {
            DoubleBuffered = true;
            ResizeRedraw = true;
            BackColor = Color.Transparent;
            Fill = HubTheme.Surface;
            Corners = HubCorners.All;
        }

        protected override void OnPaintBackground(PaintEventArgs e)
        {
            base.OnPaintBackground(e);
            var bounds = ClientRectangle;
            if (!Outline.IsEmpty || Radius > 0)
                HubTheme.Box(e.Graphics, bounds, Radius, Fill, Outline, Corners);
            else
            {
                using (var brush = new SolidBrush(Fill))
                    e.Graphics.FillRectangle(brush, bounds);
            }
            using (var pen = new Pen(HubTheme.Outline))
            {
                if (DividerAbove)
                    e.Graphics.DrawLine(pen, 0, 0, Width, 0);
                if (DividerBelow)
                    e.Graphics.DrawLine(pen, 0, Height - 1, Width, Height - 1);
            }
        }
    }

    public sealed class HubGlyph : Label
    {
        public HubGlyph()
        {
            TextAlign = ContentAlignment.MiddleCenter;
            ForeColor = HubTheme.Accent;
            BackColor = Color.Transparent;
        }

        protected override void OnPaintBackground(PaintEventArgs e)
        {
            base.OnPaintBackground(e);
            HubTheme.Box(e.Graphics, Rectangle.Inflate(ClientRectangle, -1, -1), 9,
                Enabled ? HubTheme.Tint : HubTheme.Disabled, Color.Empty);
        }
    }

    public sealed class HubAction : Button
    {
        public bool Primary { get; set; }
        private bool hover;
        private bool pressed;

        public HubAction()
        {
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint |
                ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw |
                ControlStyles.Opaque, true);
            FlatStyle = FlatStyle.Flat;
            BackColor = HubTheme.Surface;
            UseVisualStyleBackColor = false;
        }

        protected override void OnMouseEnter(EventArgs e) { base.OnMouseEnter(e); hover = true; Invalidate(); }
        protected override void OnMouseLeave(EventArgs e) { base.OnMouseLeave(e); hover = pressed = false; Invalidate(); }
        protected override void OnMouseDown(MouseEventArgs e) { base.OnMouseDown(e); pressed = e.Button == MouseButtons.Left; Invalidate(); }
        protected override void OnMouseUp(MouseEventArgs e) { base.OnMouseUp(e); pressed = false; Invalidate(); }
        protected override void OnEnabledChanged(EventArgs e) { base.OnEnabledChanged(e); Invalidate(); }
        protected override void OnGotFocus(EventArgs e) { base.OnGotFocus(e); Invalidate(); }
        protected override void OnLostFocus(EventArgs e) { base.OnLostFocus(e); Invalidate(); }

        protected override void OnPaint(PaintEventArgs e)
        {
            // The curve must blend into an opaque backing, even on a partial repaint.
            using (var backing = new SolidBrush(BackColor))
                e.Graphics.FillRectangle(backing, ClientRectangle);
            Color fill = Primary ? HubTheme.Accent : Color.White;
            Color stroke = Primary ? HubTheme.Accent : HubTheme.Outline;
            Color ink = Primary ? Color.White : HubTheme.Ink;
            if (!Enabled)
            {
                fill = HubTheme.Disabled;
                stroke = HubTheme.Outline;
                ink = HubTheme.DisabledInk;
            }
            else if (hover || pressed || Focused)
            {
                stroke = Focused ? HubTheme.Focus : HubTheme.Accent;
                if (Primary)
                    fill = pressed ? ColorTranslator.FromHtml("#13447F") : ColorTranslator.FromHtml("#164E92");
                else
                    fill = pressed ? HubTheme.Tint : HubTheme.Hover;
            }
            HubTheme.Box(e.Graphics, Rectangle.Inflate(ClientRectangle, -1, -1), 8, fill, stroke);
            TextRenderer.DrawText(e.Graphics, Text, Font, ClientRectangle, ink,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter |
                TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis);
        }
    }

    public sealed class HubTabPage : TabPage
    {
        public char Glyph { get; set; }
    }

    public sealed class HubTabControl : TabControl
    {
        public bool Secondary { get; set; }
        private int hovered = -1;
        private readonly Font glyphFont = new Font("Segoe MDL2 Assets", 11.0f);

        public HubTabControl()
        {
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint |
                ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
            Multiline = true;
            Padding = new Point(24, 9);
            ItemSize = new Size(0, 46);
        }

        private int StripHeight
        {
            get
            {
                if (!IsHandleCreated || TabCount == 0)
                    return ItemSize.Height + 4;
                int bottom = 0;
                for (int i = 0; i < TabCount; i++)
                    bottom = Math.Max(bottom, GetTabRect(i).Bottom);
                return bottom + 4;
            }
        }

        public override Rectangle DisplayRectangle
        {
            get { int top = StripHeight; return new Rectangle(0, top, Width, Math.Max(0, Height - top)); }
        }

        protected override void OnSelectedIndexChanged(EventArgs e)
        {
            base.OnSelectedIndexChanged(e);
            Invalidate();
        }

        protected override void OnMouseMove(MouseEventArgs e)
        {
            base.OnMouseMove(e);
            int next = -1;
            for (int i = 0; i < TabCount; i++)
                if (GetTabRect(i).Contains(e.Location)) { next = i; break; }
            if (hovered != next) { hovered = next; Invalidate(); }
        }

        protected override void OnMouseLeave(EventArgs e)
        {
            base.OnMouseLeave(e);
            hovered = -1;
            Invalidate();
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            int top = StripHeight;
            e.Graphics.Clear(Color.White);
            using (var strip = new SolidBrush(Secondary ? Color.White : HubTheme.Surface))
                e.Graphics.FillRectangle(strip, 0, 0, Width, top);
            using (var border = new Pen(HubTheme.Outline))
                e.Graphics.DrawLine(border, 0, top - 1, Width, top - 1);
            for (int i = 0; i < TabCount; i++)
            {
                TabPage page = TabPages[i];
                bool selected = i == SelectedIndex;
                bool enabled = page.Enabled && !Equals(page.Tag, "ComingSoon");
                Color ink = !enabled ? HubTheme.DisabledInk : selected ? HubTheme.Accent : HubTheme.Ink;
                Rectangle header = GetTabRect(i);
                Rectangle tab = Rectangle.Intersect(
                    Rectangle.FromLTRB(header.Left + 3, header.Top + 4, header.Right - 3, header.Bottom - 2),
                    new Rectangle(3, 0, Math.Max(0, Width - 6), Math.Max(0, top - 3)));
                if (tab.Width < 8 || tab.Height < 8)
                    continue;
                if (selected || (enabled && i == hovered))
                    HubTheme.Box(e.Graphics, tab, 8, selected ? HubTheme.Tint : HubTheme.Hover,
                        selected ? (Focused ? HubTheme.Focus : HubTheme.Accent) : Color.Empty);
                DrawCaption(e.Graphics, page, tab, ink, enabled);
            }
        }

        private void DrawCaption(Graphics graphics, TabPage page, Rectangle tab, Color ink, bool enabled)
        {
            const TextFormatFlags measureFlags = TextFormatFlags.SingleLine |
                TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding;
            const TextFormatFlags drawFlags = measureFlags | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis;
            var unbounded = new Size(Int32.MaxValue, Int32.MaxValue);
            var iconPage = page as HubTabPage;
            string glyph = iconPage == null || iconPage.Glyph == '\0' ? String.Empty : iconPage.Glyph.ToString();
            int glyphWidth = glyph.Length == 0 ? 0 : TextRenderer.MeasureText(graphics, glyph, glyphFont, unbounded, measureFlags).Width + 2;
            int iconSpace = glyphWidth == 0 ? 0 : glyphWidth + 7;
            int textWidth = Math.Min(TextRenderer.MeasureText(graphics, page.Text, Font, unbounded, measureFlags).Width + 2,
                Math.Max(0, tab.Width - iconSpace - 12));
            int left = tab.Left + Math.Max(6, (tab.Width - iconSpace - textWidth) / 2);
            if (glyphWidth > 0)
                TextRenderer.DrawText(graphics, glyph, glyphFont, new Rectangle(left, tab.Top, glyphWidth, tab.Height),
                    enabled ? HubTheme.Accent : HubTheme.DisabledInk, drawFlags);
            if (textWidth > 0)
                TextRenderer.DrawText(graphics, page.Text, Font, new Rectangle(left + iconSpace, tab.Top, textWidth, tab.Height), ink, drawFlags);
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
                glyphFont.Dispose();
            base.Dispose(disposing);
        }
    }
}
