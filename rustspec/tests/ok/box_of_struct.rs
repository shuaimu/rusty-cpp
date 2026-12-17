struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

// Dropping a box drops its content.
fn main() {
    let b = Box::new(D { id: 1 });
    let c = Box::new(Box::new(D { id: 2 }));
    println!("{}", b.id + c.id);
}
