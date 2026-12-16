struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

struct In {
    p: D,
    q: D,
}

struct Out {
    first: D,
    mid: In,
    last: Box<D>,
}

// Nested fields are dropped depth first, in declaration order.
fn main() {
    let o = Out { last: Box::new(D { id: 5 }), mid: In { q: D { id: 3 }, p: D { id: 2 } }, first: D { id: 1 } };
    println!("{}", 0);
}
