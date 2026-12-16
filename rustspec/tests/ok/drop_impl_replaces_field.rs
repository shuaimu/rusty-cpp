struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

struct Outer {
    inner: D,
    k: i32,
}

impl Drop for Outer {
    fn drop(&mut self) {
        println!("{}", self.k);
        self.inner = D { id: self.k + 100 };
        println!("{}", self.k + 1);
    }
}

// Assigning a field inside drop drops the old field value at once; the new
// value is dropped after the impl.
fn main() {
    let o = Outer { inner: D { id: 1 }, k: 10 };
}
