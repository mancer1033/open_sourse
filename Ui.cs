using System; using System.Collections.Generic; using System.Diagnostics; using System.Drawing; using System.Drawing.Drawing2D;
using System.IO; using System.Linq; using System.Text; using System.Windows.Forms;

class Canvas : Panel { public Canvas() { DoubleBuffered = true; } }

static class G {
    public static Color Bg = Color.FromArgb(17,18,26), Side = Color.FromArgb(11,12,18), Card = Color.FromArgb(31,33,47),
        Accent = Color.FromArgb(88,101,242), Pink = Color.FromArgb(235,69,158), Txt = Color.FromArgb(236,237,246), Dim = Color.FromArgb(135,140,165);
    public static GraphicsPath Round(RectangleF r, float d) {
        var p = new GraphicsPath();
        p.AddArc(r.X, r.Y, d, d, 180, 90); p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90); p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        p.CloseFigure(); return p;
    }
    public static Color Mix(Color a, Color b, float t) {
        return Color.FromArgb((int)(a.R + (b.R - a.R) * t), (int)(a.G + (b.G - a.G) * t), (int)(a.B + (b.B - a.B) * t));
    }
}

class Soft : Control {
    public Color Fill; float hover; bool over, down;
    public Soft() { DoubleBuffered = true; Cursor = Cursors.Hand; Font = new Font("Segoe UI Semibold", 10); }
    protected override void OnMouseEnter(EventArgs e) { over = true; }
    protected override void OnMouseLeave(EventArgs e) { over = down = false; }
    protected override void OnMouseDown(MouseEventArgs e) { down = true; Invalidate(); }
    protected override void OnMouseUp(MouseEventArgs e) { down = false; Invalidate(); }
    protected override void OnEnabledChanged(EventArgs e) { Invalidate(); }
    public void Animate() {
        float to = over && Enabled ? 1 : 0;
        if (Math.Abs(to - hover) < .01f) return;
        hover += (to - hover) * .18f; Invalidate();
    }
    protected override void OnPaint(PaintEventArgs e) {
        var g = e.Graphics; g.SmoothingMode = SmoothingMode.AntiAlias; g.Clear(Parent.BackColor);
        var c = G.Mix(Fill, Color.White, hover * .14f);
        if (!Enabled) c = G.Mix(Fill, Parent.BackColor, .55f);
        float inset = down ? 2.5f : 1;
        using (var p = G.Round(new RectangleF(inset, inset, Width - 2 * inset, Height - 2 * inset), 18))
        using (var b = new SolidBrush(c)) g.FillPath(b, p);
        TextRenderer.DrawText(g, Text, Font, ClientRectangle, Enabled ? G.Txt : G.Dim, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter);
    }
}

partial class Hub {
    static string[] Steps = { "Поиск Discord", "Git", "Node.js", "pnpm", "Equicord", "Плагины и DevBadge", "Сборка", "Внедрение в Discord", "Ярлык и автообновление" };
    Panel[] pages = new Panel[3]; List<Soft> softs = new List<Soft>(), actions = new List<Soft>();
    Canvas splash, steps, bar; Panel mark; Soft start, skip; CheckBox firstAuto; TextBox firstProxy;
    CheckedListBox list; TextBox log, source, proxy; CheckBox autoUpd, autoNew; Label status;
    int pct, step = -1, page, angle, closeIn = -1; float shown; bool loaded, failed; Process proc;

    static void Main_() { }
    protected override CreateParams CreateParams { get { var c = base.CreateParams; c.ExStyle |= 0x02000000; return c; } }
    T Add<T>(Control parent, T c, int x, int y, int w, int h) where T : Control { c.SetBounds(x, y, w, h); parent.Controls.Add(c); return c; }
    Label Lbl(Control p, string t, int x, int y, int w, int h, float size, Color col) {
        return Add(p, new Label { Text = t, ForeColor = col, BackColor = Color.Transparent, Font = new Font("Segoe UI", size) }, x, y, w, h);
    }
    Soft Btn(Control p, string t, int x, int y, int w, int h, Color col, Action click) {
        var b = Add(p, new Soft { Text = t, Fill = col }, x, y, w, h);
        b.Click += (s, e) => click(); softs.Add(b); return b;
    }
    void Act(Control p, string t, int x, int y, int w, int h, Color col, Action click) { actions.Add(Btn(p, t, x, y, w, h, col, click)); }

    Hub() {
        Text = "Equicord Plugin Hub"; ClientSize = new Size(940, 620); BackColor = G.Bg; ForeColor = G.Txt; Opacity = 0;
        FormBorderStyle = FormBorderStyle.FixedSingle; MaximizeBox = false; StartPosition = FormStartPosition.CenterScreen;
        try { Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath); } catch { }

        var side = Add(this, new Canvas { BackColor = G.Side }, 0, 0, 200, 400);
        Lbl(side, "EQUICORD\nPlugin Hub", 20, 22, 175, 60, 14, G.Txt);
        mark = Add(side, new Panel { BackColor = G.Pink }, 0, 112, 4, 36);
        var names = new[] { "Главная", "Плагины", "Настройки" };
        for (int i = 0; i < 3; i++) {
            int n = i;
            Btn(side, names[i], 14, 108 + i * 52, 172, 44, G.Card, () => Go(n));
            pages[i] = Add(this, new Canvas { BackColor = G.Bg, Visible = i == 0 }, 200, 0, 740, 400);
        }

        var hero = Add(pages[0], new Canvas(), 24, 24, 692, 230);
        hero.Paint += (s, e) => {
            var g = e.Graphics; g.SmoothingMode = SmoothingMode.AntiAlias;
            using (var p = G.Round(new RectangleF(0, 0, 691, 229), 28))
            using (var b = new LinearGradientBrush(new Rectangle(0, 0, 692, 230), G.Accent, G.Pink, 25f)) g.FillPath(b, p);
            using (var b = new SolidBrush(Color.FromArgb(28, 255, 255, 255))) { g.FillEllipse(b, 500, -60, 240, 240); g.FillEllipse(b, 430, 130, 150, 150); }
            using (var f = new Font("Segoe UI", 24, FontStyle.Bold)) g.DrawString("Твой Discord,\nпрокачанный", f, Brushes.White, 28, 40);
            using (var f = new Font("Segoe UI", 11)) g.DrawString("Equicord и кастомные плагины в пару кликов", f, Brushes.White, 32, 165);
        };
        Act(pages[0], "УСТАНОВИТЬ ВСЁ", 24, 284, 300, 76, G.Accent, Welcome);
        Act(pages[0], "Обновить", 340, 284, 120, 76, G.Card, () => Run("update"));
        Act(pages[0], "Починить", 468, 284, 120, 76, G.Card, () => Run("repair"));
        Act(pages[0], "▶ Discord", 596, 284, 120, 76, G.Card, () => Run("play"));

        list = Add(pages[1], new CheckedListBox { BackColor = G.Card, ForeColor = G.Txt, BorderStyle = BorderStyle.None, CheckOnClick = true, Font = new Font("Segoe UI", 11), IntegralHeight = false }, 24, 24, 692, 280);
        Lbl(pages[1], "DevBadge — обязательный плагин, ставится всегда.", 24, 312, 600, 24, 9, G.Dim);
        Act(pages[1], "Установить выбранные", 24, 342, 220, 44, G.Accent, () => Pick("add"));
        Act(pages[1], "Удалить выбранные", 256, 342, 200, 44, G.Card, () => Pick("remove"));
        Act(pages[1], "Обновить список", 556, 342, 160, 44, G.Card, () => Run("list"));

        var p2 = pages[2];
        Lbl(p2, "Источник плагинов (GitHub, zip или папка)", 24, 24, 600, 24, 10, G.Dim);
        source = Add(p2, new TextBox { BackColor = G.Card, ForeColor = G.Txt }, 24, 50, 692, 28);
        Lbl(p2, "Прокси (пусто = без прокси)", 24, 96, 600, 24, 10, G.Dim);
        proxy = Add(p2, new TextBox { BackColor = G.Card, ForeColor = G.Txt }, 24, 122, 692, 28);
        autoUpd = Add(p2, new CheckBox { Text = "Автопроверка при входе и каждые 6 часов", Checked = false }, 24, 170, 680, 30);
        Lbl(p2, "Проверка и установка открывают видимое окно PowerShell.", 24, 198, 680, 18, 8, G.Dim);
        autoNew = Add(p2, new CheckBox { Text = "Автоматически ставить новые плагины из источника", Checked = true }, 24, 224, 680, 30);
        Act(p2, "Сохранить", 24, 272, 180, 44, G.Accent, () => Run("settings"));
        Act(p2, "Создать ярлык", 216, 272, 180, 44, G.Card, () => Run("shortcut"));

        status = Lbl(this, "Готов", 24, 408, 890, 24, 10, G.Txt);
        bar = Add(this, new Canvas(), 24, 436, 892, 12);
        bar.Paint += (s, e) => {
            var g = e.Graphics; g.SmoothingMode = SmoothingMode.AntiAlias;
            using (var p = G.Round(new RectangleF(0, 0, 891, 11), 11)) using (var b = new SolidBrush(G.Card)) g.FillPath(b, p);
            float w = 891 * shown / 100; if (w < 12) return;
            using (var p = G.Round(new RectangleF(0, 0, w, 11), 11)) using (var b = new LinearGradientBrush(new Rectangle(0, 0, 892, 12), G.Accent, G.Pink, 0f)) g.FillPath(b, p);
        };
        log = Add(this, new TextBox { Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Vertical, BackColor = G.Side, ForeColor = G.Dim, BorderStyle = BorderStyle.None, Font = new Font("Consolas", 9) }, 24, 460, 892, 144);

        splash = Add(this, new Canvas { BackColor = G.Bg, Visible = false }, 0, 0, 940, 400);
        Lbl(splash, "Первая\nустановка", 40, 40, 300, 110, 26, G.Txt);
        Lbl(splash, "Найду Discord, скачаю всё нужное, соберу и применю. Discord перезапустится.", 44, 160, 300, 80, 10, G.Dim);
        firstAuto = Add(splash, new CheckBox { Text = "Проверять при входе и каждые 6 часов", Checked = false }, 44, 236, 330, 26);
        Lbl(splash, "Прокси, если сайты не открываются", 44, 266, 300, 20, 9, G.Dim);
        firstProxy = Add(splash, new TextBox { BackColor = G.Card, ForeColor = G.Txt }, 44, 288, 250, 26);
        start = Btn(splash, "Начать установку", 44, 322, 250, 42, G.Accent, () => { autoUpd.Checked = firstAuto.Checked; proxy.Text = firstProxy.Text; Run("setup"); });
        skip = Btn(splash, "Назад", 44, 369, 250, 28, G.Card, () => { splash.Hide(); Run("list"); });
        steps = Add(splash, new Canvas(), 380, 24, 520, 360);
        steps.Paint += DrawSteps;
        splash.BringToFront();

        var timer = new Timer { Interval = 15 };
        timer.Tick += (s, e) => Tick(); timer.Start();
        Shown += (s, e) => {
            var dir = Path.GetDirectoryName(Engine()); var home = Path.Combine(dir, "EquicordPluginHub.exe");
            if (!File.Exists(Path.Combine(dir, "setup.done"))) { Welcome(); return; }
            if (Application.ExecutablePath != home) try { File.Copy(Application.ExecutablePath, home, true); } catch { }
            Run("list");
        };
        FormClosing += (s, e) => {
            if (proc == null) return;
            if (MessageBox.Show("Идёт работа. Прервать и выйти?", Text, MessageBoxButtons.YesNo) != DialogResult.Yes) { e.Cancel = true; return; }
            try { Process.Start(new ProcessStartInfo("taskkill", "/T /F /PID " + proc.Id) { CreateNoWindow = true, UseShellExecute = false }); } catch { }
        };
    }

    void Welcome() {
        if (proc != null) return;
        skip.Visible = File.Exists(Path.Combine(Path.GetDirectoryName(Engine()), "setup.done"));
        firstProxy.Text = proxy.Text; step = -1; closeIn = -1; start.Text = "Начать установку"; splash.Top = -400; splash.Show(); splash.BringToFront();
    }
    void DrawSteps(object s, PaintEventArgs e) {
        var g = e.Graphics; g.SmoothingMode = SmoothingMode.AntiAlias;
        using (var f = new Font("Segoe UI", 11))
        for (int k = 0; k < Steps.Length; k++) {
            int y = k * 39; bool now = k == step;
            using (var p = G.Round(new RectangleF(0, y, 519, 34), 14)) using (var b = new SolidBrush(now ? G.Card : G.Side)) g.FillPath(b, p);
            var col = k < step ? G.Accent : now ? G.Pink : G.Dim;
            using (var pen = new Pen(col, 2.5f)) {
                if (now && !failed) g.DrawArc(pen, 14, y + 8, 18, 18, angle, 260);
                else if (now) { g.DrawLine(pen, 17, y + 11, 29, y + 23); g.DrawLine(pen, 29, y + 11, 17, y + 23); }
                else if (k < step) g.DrawLines(pen, new[] { new Point(16, y + 17), new Point(21, y + 23), new Point(31, y + 12) });
                else g.DrawEllipse(pen, 18, y + 12, 10, 10);
            }
            TextRenderer.DrawText(g, Steps[k], f, new Point(46, y + 6), k <= step ? G.Txt : G.Dim);
        }
    }
    void Tick() {
        if (Opacity < 1) Opacity = Math.Min(1, Opacity + .07);
        foreach (var b in softs) b.Animate();
        var pg = pages[page]; if (pg.Left > 200) pg.Left = 200 + (int)((pg.Left - 200) * .8);
        int d = 112 + page * 52 - mark.Top; if (d != 0) mark.Top += d / 4 + Math.Sign(d);
        if (closeIn > 0) closeIn--;
        if (splash.Visible) {
            if (closeIn == 0) { splash.Top -= Math.Max(6, (splash.Top + 420) / 8); if (splash.Top <= -400) { splash.Hide(); closeIn = -1; Run("list"); } }
            else if (splash.Top < 0) splash.Top = (int)(splash.Top * .82);
            if (proc != null) { angle = (angle + 8) % 360; steps.Invalidate(); }
        }
        if (Math.Abs(pct - shown) > .1f) { shown += (pct - shown) * .1f; bar.Invalidate(); }
    }
    void Go(int n) { if (n == page) return; pages[page].Hide(); page = n; pages[n].Left = 270; pages[n].Show(); }

    void Pick(string action) {
        if (list.CheckedItems.Count == 0) { MessageBox.Show("Отметь плагины галочками.", Text); return; }
        if (action == "remove" && autoNew.Checked) { MessageBox.Show("Сначала выключи в настройках автоустановку новых плагинов, иначе удалённые вернутся.", Text); return; }
        if (action == "remove" && MessageBox.Show("Удалить отмеченные плагины? Свои удалятся безвозвратно.", Text, MessageBoxButtons.YesNo) != DialogResult.Yes) return;
        Run(action);
    }
    void Busy(bool busy) { foreach (var b in actions) b.Enabled = !busy; start.Enabled = skip.Enabled = !busy; }

    void Run(string action) {
        if (proc != null) return;
        var i = Ps("-Action " + action);
        i.RedirectStandardOutput = i.RedirectStandardError = true;
        i.StandardOutputEncoding = i.StandardErrorEncoding = Encoding.UTF8;
        var env = i.EnvironmentVariables;
        env["EQ_GUI"] = "1";
        env["EQ_SET"] = loaded ? "1" : "0"; env["EQ_SOURCE"] = source.Text.Trim(); env["EQ_PROXY"] = proxy.Text.Trim();
        env["EQ_AUTOUPD"] = autoUpd.Checked ? "1" : "0"; env["EQ_AUTONEW"] = autoNew.Checked ? "1" : "0";
        env["EQ_PICK"] = string.Join("|", list.CheckedItems.Cast<object>().Select(o => o.ToString().Split(new[] { ' ' })[0]).ToArray());
        if (action == "list") list.Items.Clear();
        failed = false; pct = 4;
        status.Text = action == "list" ? "Загружаю список плагинов..." : "Работаю...";
        Busy(true);
        proc = new Process { StartInfo = i, EnableRaisingEvents = true };
        DataReceivedEventHandler h = (s, e) => { if (e.Data != null) BeginInvoke((Action)(() => Line(e.Data))); };
        proc.OutputDataReceived += h; proc.ErrorDataReceived += h;
        proc.Exited += (s, e) => { proc.WaitForExit(); BeginInvoke((Action)(() => Done(action))); };
        try { proc.Start(); proc.BeginOutputReadLine(); proc.BeginErrorReadLine(); }
        catch (Exception ex) { proc = null; Line(ex.Message); status.Text = "Не удалось запустить PowerShell"; Busy(false); }
    }
    void Line(string t) {
        var f = t.Split(new[] { '|' });
        if (f[0] == "@@STEP" && f.Length == 2) { step = int.Parse(f[1]); pct = 4 + step * 10; steps.Invalidate(); return; }
        if (f[0] == "@@CFG" && f.Length == 5) { source.Text = f[1]; proxy.Text = f[2]; autoNew.Checked = f[3] == "1"; autoUpd.Checked = f[4] == "1"; loaded = true; return; }
        if (f[0] == "@@PL" && f.Length == 3) { list.Items.Add(f[1] + (f[2] == "1" ? "   ✓ установлен" : f[2] == "2" ? "   (свой)" : "")); return; }
        log.AppendText(t + Environment.NewLine);
        if (t.StartsWith("ОШИБКА")) { failed = true; status.Text = t; }
        if (t.StartsWith("Инфо:") || t.StartsWith("Готово:")) { status.Text = t.Substring(t.IndexOf(':') + 2); if (!splash.Visible && pct < 90) pct += 7; }
    }
    void Done(string action) {
        failed |= proc.ExitCode != 0; proc = null; Busy(false);
        pct = failed ? 0 : 100;
        if (!failed) status.Text = "Готово";
        if (action == "setup") {
            if (failed) start.Text = "Повторить";
            else { step = Steps.Length; closeIn = 70; }
            steps.Invalidate();
        } else if (!failed && (action == "add" || action == "remove" || action == "update")) Run("list");
    }
}
