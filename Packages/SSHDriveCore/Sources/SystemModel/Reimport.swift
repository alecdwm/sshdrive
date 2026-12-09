import Foundation
import ProviderCore

extension ModelDomain {

    // MARK: `reimportItems(below:)` (`MQ-089`)

    /// `NSFileProviderManager.reimportItems(below:)`.
    ///
    /// `MQ-089`: the system offers the item and everything it holds on disk below it back
    /// as `createItem`s with `mayAlreadyExist`, a parent before its children, and the reply
    /// settles each one (`finish(created:)`). A file hands over its contents when its bytes
    /// are on disk, an empty file included, and none when it is dataless. An edit or a
    /// create waiting to upload in the subtree is not sent again as itself, because the
    /// reimport's create carries the bytes on disk, and what the subtree held after
    /// `.cannotSynchronize` leaves the pending set with it (`MQ-087`). Once every item is
    /// answered the system lists the root, the item and the directories below it again,
    /// and calls nothing else.
    ///
    /// A child is offered once its parent's create has been answered with an item, so
    /// nothing below a directory is offered while its create fails (`MQ-087`). An item
    /// with a deletion waiting is not on disk and is not offered. confidence: measured on
    /// 27.2 alone, and a waiting deletion not at all.
    public func reimportItems(below identifier: ProviderItemIdentifier) {
        guard quirks.bool(.reimportOffersEachItemAsACreate) else { return }
        calls.append(.reimportItems(below: identifier.rawValue))
        var subtree = replica.descendants(of: identifier)
        if identifier != .rootContainer, let item = replica.item(identifier) {
            subtree.insert(item, at: 0)
        }
        let deleted = Set(queued.filter { $0.kind == .delete }.map(\.identifier))
        let members = Set(
            subtree.filter { item in
                !item.isSystemOwned && !item.isLocalOnly && !deleted.contains(item.identifier)
                    && !replica.ancestors(of: item.identifier).contains {
                        deleted.contains($0.identifier)
                    }
            }.map(\.identifier))
        queued.removeAll { members.contains($0.identifier) }
        throttledWrites.removeAll { members.contains($0.identifier) }
        heldListings.removeAll { members.contains($0) }
        reimportWaiting.formUnion(members)
        reimportTops.append(identifier)
        if identifier == .rootContainer {
            offerReimportedChildren(of: .rootContainer)
        } else {
            offerReimport(identifier)
        }
        finishReimportIfSettled()
    }

    /// A create's reply carried an item, or none and the item left the disk: offer what
    /// waits below it, and once every item is answered, list again.
    func reimportAnswered(_ write: PendingWrite, as identifier: ProviderItemIdentifier?) {
        guard write.template?.mayAlreadyExist == true else { return }
        if let identifier {
            if let index = reimportTops.firstIndex(of: write.identifier) {
                reimportTops[index] = identifier
            }
            offerReimportedChildren(of: identifier)
        }
        finishReimportIfSettled()
    }

    private func offerReimportedChildren(of parent: ProviderItemIdentifier) {
        for child in replica.children(of: parent) where reimportWaiting.contains(child.identifier) {
            offerReimport(child.identifier)
        }
    }

    private func offerReimport(_ identifier: ProviderItemIdentifier) {
        guard reimportWaiting.remove(identifier) != nil, let item = replica.item(identifier)
        else { return }
        let template = ItemTemplate(
            parentIdentifier: item.parentIdentifier, filename: item.filename,
            isDirectory: item.isDirectory, isSymlink: item.isSymlink,
            symlinkTarget: item.symlinkTarget, modificationDate: item.mtime,
            tagData: item.tagData,
            contentsOffered: !item.isDirectory && !item.isSymlink && item.isDownloaded,
            mayAlreadyExist: true)
        enqueue(
            PendingWrite(
                sequence: 0, kind: .create, identifier: identifier, filename: item.filename,
                changedFields: [], changes: ItemChanges(), template: template))
    }

    /// The listing that ends a reimport: the root, then each item a reimport was asked
    /// for and every directory below it, parents first. It waits while any item the
    /// reimport offered is unanswered, or held after `.cannotSynchronize`.
    private func finishReimportIfSettled() {
        reimportWaiting = reimportWaiting.filter { replica.contains($0) }
        let unanswered = (queued + throttledWrites).contains {
            $0.kind == .create && $0.template?.mayAlreadyExist == true
        }
        guard !reimportTops.isEmpty, reimportWaiting.isEmpty, !unanswered else { return }
        var containers: [ProviderItemIdentifier] = [.rootContainer]
        for top in reimportTops {
            guard top == .rootContainer || replica.item(top)?.isDirectory == true else { continue }
            containers.append(top)
            containers += replica.descendants(of: top).filter(\.isDirectory).map(\.identifier)
        }
        reimportTops.removeAll()
        var listed: Set<ProviderItemIdentifier> = []
        for container in containers where listed.insert(container).inserted {
            relist(container)
        }
    }
}
