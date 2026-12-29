import Foundation
import CoreGraphics

func checkContacts() {
    let frame = CGRect(x: 0, y: 180, width: 1024, height: 768)
    let start = Contact.normalize(CGPoint(x: 50, y: 300), in: frame)
    let inside = Contact.normalize(CGPoint(x: 512, y: 400), in: frame)
    let bar = Contact.normalize(CGPoint(x: 50, y: 100), in: frame)
    var contact = Contact()
    precondition(bar == nil)
    precondition(contact.begin(bar) == nil && contact.end(inside) == nil)
    precondition(contact.begin(start) != nil)
    precondition(contact.move(inside) != nil && contact.move(bar) == nil)
    precondition(contact.end(bar)?.0 == 0.5 && !contact.active)
    precondition(contact.end(inside) == nil && contact.move(inside) == nil)
    precondition(contact.begin(start) != nil && contact.end() != nil && contact.end() == nil)
    print("  ✅ contact inside, black bars, cancellation and exactly one release")
}
checkContacts()
