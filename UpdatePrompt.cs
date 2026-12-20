using System; using System.Collections.Generic; using System.Drawing; using System.Linq;
using System.Windows.Forms; using Thread = System.Threading.Thread;

class UpdatePrompt : Form {
    int pending; Timer closeTimer; int y = 24;

    Label Lbl(string t, int h, float size, Color col) {
        var l = new Label { Text = t, ForeColor = col, Font = new Font("Segoe UI", size), AutoSize = false };
        l.SetBounds(24, y, 412, h); Controls.Add(l); y += h + 6; return l;
    }

    public UpdatePrompt(bool core, List<string> plUpd, List<string> newPl, bool missing) {
        Text = "Equicord Plugin Hub"; BackColor = G.Bg; ForeColor = G.Txt;
        FormBorderStyle = FormBorderStyle.FixedDialog; MaximizeBox = MinimizeBox = false;
        StartPosition = FormStartPosition.CenterScreen; TopMost = true; ShowInTaskbar = true;
        try { Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath); } catch { }
        ClientSize = new Size(460, 1);

        Lbl("Equicord Plugin Hub", 30, 15, G.Txt);

        var updBtns = new List<Soft>(); Label updStatus = null;
        bool updSection = core || plUpd.Count > 0;
        if (updSection) {
            var items = new List<string>(); if (core) items.Add("Equicord"); items.AddRange(plUpd);
            Lbl("Доступно обновление: " + string.Join(", ", items), 40, 10, G.Dim);
            var b1 = new Soft { Text = "Да", Fill = G.Accent }; b1.SetBounds(24, y, 130, 40); Controls.Add(b1);
            var b2 = new Soft { Text = "Нет", Fill = G.Card }; b2.SetBounds(162, y, 130, 40); Controls.Add(b2);
            updStatus = new Label { Text = "", ForeColor = G.Dim, Font = new Font("Segoe UI", 9), AutoSize = false };
            updStatus.SetBounds(300, y, 136, 40); Controls.Add(updStatus);
            updBtns.Add(b1); updBtns.Add(b2);
            b1.Click += (s, e) => Run("applyupdates", updBtns, updStatus);
            b2.Click += (s, e) => { foreach (var b in updBtns) b.Enabled = false; updStatus.Text = "Пропущено"; Resolve(); };
            pending++;
            y += 50;
        }

        var newBtns = new List<Soft>(); Label newStatus = null;
        if (newPl.Count > 0) {
            Lbl("Новые плагины: " + string.Join(", ", newPl), 40, 10, G.Dim);
            var b3 = new Soft { Text = "Скачать новые плагины", Fill = G.Accent }; b3.SetBounds(24, y, 260, 40); Controls.Add(b3);
            newStatus = new Label { Text = "", ForeColor = G.Dim, Font = new Font("Segoe UI", 9), AutoSize = false };
            newStatus.SetBounds(292, y, 144, 40); Controls.Add(newStatus);
            newBtns.Add(b3);
            b3.Click += (s, e) => Run("addnew", newBtns, newStatus);
            pending++;
            y += 50;
        }

        if (missing) Lbl("Equicord пропал из Discord (обычно после его обновления). Откройте Hub и нажмите «Починить».", 36, 9, G.Pink);

        var close = new Soft { Text = "Закрыть", Fill = G.Card }; close.SetBounds(24, y, 412, 36); Controls.Add(close);
        close.Click += (s, e) => Close();
        y += 50;
        ClientSize = new Size(460, y);

        var t = new Timer { Interval = 15 };
        t.Tick += (s, e) => { foreach (Control c in Controls) { var so = c as Soft; if (so != null) so.Animate(); } };
        t.Start();
        closeTimer = new Timer { Interval = 1800 };
        closeTimer.Tick += (s, e) => { closeTimer.Stop(); Close(); };
    }

    void Resolve() { pending--; if (pending <= 0) closeTimer.Start(); }

    void Run(string action, List<Soft> btns, Label status) {
        foreach (var b in btns) b.Enabled = false;
        status.Text = "Работаю...";
        var th = new Thread(() => {
            bool ok; Hub.RunSync("-Action " + action, out ok);
            BeginInvoke((Action)(() => { status.Text = ok ? "Готово" : "Ошибка"; Resolve(); }));
        });
        th.IsBackground = true; th.Start();
    }
}
