# Pulizia remota PC

Aprire **Manutenzione PC › Pulizia remota PC**. Inserire il nome di un PC Windows, scegliere l'account Windows corrente o immettere credenziali amministrative alternative, quindi leggere l'inventario dei profili.

La tabella mostra il profilo locale, l'ultimo utilizzo disponibile e lo stato dell'account in Active Directory, consultata in lettura. I filtri aiutano a trovare i profili da esaminare. L'inventario può essere esportato in CSV.

La rimozione riguarda i profili locali selezionati. Il modulo mostra un riepilogo prima della conferma e ricontrolla i profili sul PC prima di intervenire. Il provider Windows applica la rimozione e il modulo protegge i profili speciali, in uso e quelli che non superano i controlli. Il CSV di audit conserva richieste ed esiti e si apre dalla finestra del modulo.

Il modulo usa i metodi di connessione configurati per il PC, tra WinRM, PsExec se disponibile e CIM/DCOM. La disponibilità dipende da rete, servizi del PC e autorizzazioni Windows.
