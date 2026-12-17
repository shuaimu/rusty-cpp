struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

// A block's value can move a local out; the other locals die at its end.
fn main() {
    let v = {
        let a = D { id: 1 };
        let b = D { id: 2 };
        a
    };
    println!("{}", 0);
}
