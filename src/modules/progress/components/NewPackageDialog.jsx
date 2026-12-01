import { useMemo, useState } from 'react';
import { toast } from 'sonner';
import { Loader2 } from 'lucide-react';
import { Dialog, DialogContent, DialogHeader, DialogTitle, DialogFooter } from '@/ui/dialog';
import { Button } from '@/ui/button';
import { Input } from '@/ui/input';
import { Label } from '@/ui/label';
import { Textarea } from '@/ui/textarea';
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from '@/ui/select';
import { createStaffPackage } from '@/modules/progress/lib/staffPackages';
import { singaporeTodayIso } from '@/modules/progress/lib/dates';
import { DEFAULT_SECTION_LABEL } from '@/modules/progress/lib/sectionLabel';
import { friendlyDbError } from '@/modules/progress/lib/networkError';

/**
 * Manager / Admin: start a site progress package. Photos are added afterwards in the package
 * dialog, which opens as soon as the package is created (onCreated gets the new id).
 */
export default function NewPackageDialog({ sites, onClose, onCreated }) {
    const activeSites = useMemo(() => (sites || []).filter((s) => s.is_active !== false), [sites]);
    const [siteId, setSiteId] = useState(activeSites.length === 1 ? activeSites[0].id : '');
    const [lcbId, setLcbId] = useState('');
    const [packageDate, setPackageDate] = useState(() => singaporeTodayIso());
    const [description, setDescription] = useState('');
    const [busy, setBusy] = useState(false);

    const site = activeSites.find((s) => s.id === siteId);
    const sectionLabel = site?.section_label || DEFAULT_SECTION_LABEL;

    const handleCreate = async () => {
        if (!siteId) return toast.error('Choose a site');
        if (!lcbId.trim()) return toast.error(`Enter the ${sectionLabel}`);
        if (!packageDate) return toast.error('Choose a date');
        setBusy(true);
        try {
            const id = await createStaffPackage({ siteId, lcbId: lcbId.trim(), packageDate, description: description.trim() });
            toast.success('Package created. Add photos to it now.');
            onCreated(id);
        } catch (e) {
            toast.error(friendlyDbError(e, 'Could not create package'));
            setBusy(false);
        }
    };

    return (
        <Dialog open onOpenChange={(open) => !open && !busy && onClose()}>
            <DialogContent>
                <DialogHeader>
                    <DialogTitle>New package</DialogTitle>
                </DialogHeader>
                <p className="-mt-2 text-sm text-muted-foreground">
                    Create a photo package for a site. You can add Before, During, After and Completion photos next.
                </p>
                <fieldset className="space-y-3" disabled={busy}>
                    <div className="space-y-1.5">
                        <Label>Site</Label>
                        <Select value={siteId} onValueChange={setSiteId}>
                            <SelectTrigger aria-label="Site">
                                <SelectValue placeholder={activeSites.length ? 'Choose a site' : 'No active sites'} />
                            </SelectTrigger>
                            <SelectContent>
                                {activeSites.map((s) => (
                                    <SelectItem key={s.id} value={s.id}>{s.name}</SelectItem>
                                ))}
                            </SelectContent>
                        </Select>
                    </div>
                    <div className="grid gap-3 sm:grid-cols-2">
                        <div className="space-y-1.5">
                            <Label htmlFor="new-pkg-lcb">{sectionLabel}</Label>
                            <Input
                                id="new-pkg-lcb"
                                value={lcbId}
                                onChange={(e) => setLcbId(e.target.value.slice(0, 200))}
                                placeholder={`e.g. ${sectionLabel} 12`}
                            />
                        </div>
                        <div className="space-y-1.5">
                            <Label htmlFor="new-pkg-date">Date</Label>
                            <Input
                                id="new-pkg-date"
                                type="date"
                                value={packageDate}
                                onChange={(e) => setPackageDate(e.target.value)}
                            />
                        </div>
                    </div>
                    <div className="space-y-1.5">
                        <Label htmlFor="new-pkg-desc">Description (optional)</Label>
                        <Textarea
                            id="new-pkg-desc"
                            value={description}
                            onChange={(e) => setDescription(e.target.value)}
                            rows={3}
                            placeholder="What work this package covers"
                        />
                    </div>
                </fieldset>
                <DialogFooter>
                    <Button variant="outline" onClick={onClose} disabled={busy}>
                        Cancel
                    </Button>
                    <Button onClick={handleCreate} disabled={busy || !activeSites.length}>
                        {busy ? <Loader2 className="mr-1.5 h-4 w-4 animate-spin" /> : null}
                        Create package
                    </Button>
                </DialogFooter>
            </DialogContent>
        </Dialog>
    );
}
