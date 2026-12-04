import { useState } from "react";
import { useDealVerlorenSetzen } from "@/hooks/mutations/useArbeitsplatz";
import { Dialog, DialogContent, DialogHeader, DialogTitle } from "@/components/ui/dialog";
import { Button } from "@/components/ui/button";
import { Textarea } from "@/components/ui/textarea";
import { Label } from "@/components/ui/label";

interface Props {
  dealId: string;
  dealTitle: string;
  /** Wird nicht mehr verwendet: deal_verloren_setzen waehlt die Verloren-Stufe der Pipeline selbst
   *  (gemessen 04.12.2026: jede Pipeline hat genau eine). Bleibt fuer die Aufrufer im Interface. */
  stageId: string;
  open: boolean;
  onOpenChange: (open: boolean) => void;
  onComplete: () => void;
}

// 04.12.2026 (Doing db321fac): nicht mehr set_deal_lost direkt (ohne Zugriffspruefung), sondern
// deal_verloren_setzen: admin oder zustaendig + Pipeline-Zugriff, Grund Pflicht, Notiz am Deal,
// offene Einzelmail wird zurueckgestellt. ok=false kommt als destruktiver Toast (useDealVerlorenSetzen).
export function LostReasonDialog({ dealId, dealTitle, open, onOpenChange, onComplete }: Props) {
  const [reason, setReason] = useState("");
  const verloren = useDealVerlorenSetzen();
  const grund = reason.trim();

  const speichern = () =>
    verloren.mutate(
      { dealId, grund },
      {
        onSuccess: () => {
          setReason("");
          onOpenChange(false);
          onComplete();
        },
      },
    );

  return (
    <Dialog open={open} onOpenChange={(v) => { if (!v) { onOpenChange(false); onComplete(); } else onOpenChange(true); }}>
      <DialogContent className="sm:max-w-md">
        <DialogHeader><DialogTitle>Deal verloren – "{dealTitle}"</DialogTitle></DialogHeader>
        <div className="space-y-4">
          <div className="space-y-1.5">
            <Label className="text-label">Grund für den Verlust (Pflicht)</Label>
            <Textarea value={reason} onChange={(e) => setReason(e.target.value)} placeholder="Warum wurde der Deal verloren?" rows={4} />
          </div>
          <div className="flex gap-3">
            <Button className="flex-1" variant="destructive" onClick={speichern} disabled={verloren.isPending || grund === ""}>
              {verloren.isPending ? "Speichern…" : "Als Lost markieren"}
            </Button>
            <Button variant="outline" className="flex-1" onClick={() => { onOpenChange(false); onComplete(); }}>Abbrechen</Button>
          </div>
        </div>
      </DialogContent>
    </Dialog>
  );
}
