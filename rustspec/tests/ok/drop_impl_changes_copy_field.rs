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
}

impl Drop for Outer {
    fn drop(&mut self) {
        println!("{}", 0);
        self.inner.id = 99;
    }
}

// The fields are dropped with the values the Drop impl left in them.
fn main() {
    let o = Outer { inner: D { id: 1 } };
}
