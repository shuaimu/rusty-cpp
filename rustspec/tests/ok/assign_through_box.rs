struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

struct S {
    v: i32,
    d: D,
}

// `*b = e` drops the old content; `b.v` reaches the field through the box.
fn main() {
    let mut b = Box::new(S { v: 1, d: D { id: 1 } });
    b.v = 5;
    println!("{}", b.v);
    *b = S { v: 6, d: D { id: 2 } };
    println!("{}", (*b).v);
    b.d = D { id: 3 };
    println!("{}", 0);
}
