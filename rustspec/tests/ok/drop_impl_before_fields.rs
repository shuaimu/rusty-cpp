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
    tag: i32,
}

impl Drop for Outer {
    fn drop(&mut self) {
        println!("{}", self.tag);
    }
}

// The Drop impl of a struct runs first, then its fields are dropped.
fn main() {
    let o = Outer { inner: D { id: 2 }, tag: 1 };
}
